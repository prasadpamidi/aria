import Foundation

// MARK: - ToolInvocation

/// One tool call as the pipeline ran it: what the tool returned, and
/// the text the model reads for it.
public struct ToolInvocation: Sendable {
    // MARK: Lifecycle

    public init(call: ToolCall, result: ToolExecutionResult, text: String, decision: ToolGate.Decision? = nil) {
        self.call = call
        self.result = result
        self.text = text
        self.decision = decision
    }

    // MARK: Public

    public let call: ToolCall
    /// What the tool returned, or the error it ended in (`isError`).
    public let result: ToolExecutionResult
    /// What the model reads: the result rendered, with failure guidance
    /// when it failed, and bounded to the result share.
    public let text: String
    /// What the run's `ToolGate` decided, when it has one (G3).
    public let decision: ToolGate.Decision?

    /// Whether the tool itself ran.
    public var ran: Bool {
        self.decision?.allowed ?? true
    }
}

// MARK: - ToolInvocationPipeline

/// The one path every tool call takes, whether Halyard's loop runs it or
/// a provider runs it inside its own session (G1).
///
/// FoundationModels runs tools itself: the session calls the tool and
/// feeds its output straight back into generation, so the safeguards
/// Halyard's loop applied never reached those calls. A hung server held the
/// turn for as long as it hung, and a tool that threw ended the model's
/// response, so the turn failed. Now both paths hand each call to this
/// pipeline, which in order:
///
/// 1. counts the call against the attempt's limit, when a runaway
///    guard watches it (`RunawayGuard.Progress`), and refuses it past
///    the limit;
/// 2. runs it under `timeout`, without waiting on a tool that ignores
///    cancellation;
/// 3. turns a thrown error or a timeout into a failed result carrying
///    `ToolFailure.guidance`, so the model reads the failure and the
///    turn goes on;
/// 4. bounds the text to the result share (`ToolResultAllowance` for
///    one attempt's results together, otherwise `ToolResultPolicy`);
/// 5. reports the call to `onInvocation`.
///
/// With a `ToolCallScope` (G2) it also journals the call: a repeat of a
/// call that a run ended early left open is answered from its record
/// and not run again; otherwise the call is written as pending before
/// anything else, as started just before it runs, and as finished with
/// the text the model reads. A call whose pending or started record
/// cannot be written is not run.
///
/// With a `ToolGate` in the scope (G3), the call is decided after it is
/// counted and before it starts: a denied call does not run, and the
/// model reads why as a failed result.
public struct ToolInvocationPipeline: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - timeout: How long one call may run.
    ///   - resultPolicy: Bounds what one result may cost; `nil` leaves
    ///     results whole.
    ///   - readerAvailable: Whether the model can call
    ///     `ReadToolResultTool`, so a digest's footer offers it.
    ///   - onInvocation: Told about every call once it has ended.
    ///   - scope: The ledger calls are journaled to (G2) and the gate
    ///     that decides them (G3). By
    ///     default the scope `Agent` binds for the run this pipeline is
    ///     made in, if any.
    public init(
        timeout: Duration = .seconds(60),
        resultPolicy: ToolResultPolicy? = nil,
        readerAvailable: Bool = false,
        onInvocation: (@Sendable (ToolInvocation) -> Void)? = nil,
        scope: ToolCallScope? = ToolCallScope.current
    ) {
        self.timeout = timeout
        self.resultPolicy = resultPolicy
        self.readerAvailable = readerAvailable
        self.onInvocation = onInvocation
        self.scope = scope
        self.turnStop = TurnStop.current
    }

    // MARK: Public

    /// What a tool hands back.
    public enum Output: Sendable {
        /// Structured output, rendered as canonical JSON.
        case json(JSONValue)
        /// Text the model reads as it is.
        case text(String)
    }

    /// Text for a call not started because its turn was stopping for
    /// the background (H3).
    public static let stoppedText =
        "The call was not run: the app went to the background before it started. "
            + "It is safe to call it again if it is still needed."

    /// Text for a call the ledger could not record, which is therefore
    /// not run: running a call nothing would remember is how it ends up
    /// running twice.
    public static let notRecordedText =
        "The call was not run: it could not be recorded first. Tell the user it did not happen."

    public let timeout: Duration
    public let resultPolicy: ToolResultPolicy?
    public let readerAvailable: Bool
    public let onInvocation: (@Sendable (ToolInvocation) -> Void)?
    public let scope: ToolCallScope?
    /// The stop of the turn this pipeline was made in (H3), which waits
    /// for a running call to report.
    public let turnStop: TurnStop?

    /// Run `call` through every stage; never throws.
    ///
    /// - Parameters:
    ///   - allowance: The attempt's shared result allowance, when its
    ///     results should fit the share together.
    ///   - progress: The runaway guard's record of the attempt.
    ///   - effect: What the tool changes, for the gate (G3).
    ///   - descriptorHash: The tool's `ToolDefinition.descriptorHash`
    ///     as offered, which grants are bound to (G6).
    ///   - body: Runs the tool.
    public func invoke(
        _ call: ToolCall,
        allowance: ToolResultAllowance? = nil,
        progress: RunawayGuard.Progress? = nil,
        effect: ToolEffect? = nil,
        descriptorHash: String? = nil,
        inputSchema: JSONSchema? = nil,
        _ body: @escaping @Sendable () async throws -> Output
    ) async -> ToolInvocation {
        let audit = self.scope.flatMap { scope in
            scope.audit.map {
                AuditTrail(log: $0, scope: scope, call: call, effect: effect, descriptorHash: descriptorHash)
            }
        }
        if let scope, let earlier = await Self.interrupted(matching: call, in: scope) {
            let replayed = ToolInvocation(
                call: call,
                result: ToolExecutionResult(
                    output: .string(earlier.interruptedResult.text),
                    isError: earlier.interruptedResult.isError
                ),
                text: earlier.interruptedResult.text
            )
            return await self.end(replayed, .replayed, audit, because: "an earlier, interrupted run made this call")
        }
        let journal = self.scope.flatMap { scope in
            scope.ledger.map { Journal(ledger: $0, scope: scope, call: call) }
        }
        guard await journal?.write(.pending) ?? true else {
            return await self.notRecorded(call, audit)
        }
        if let progress, !progress.mark() {
            let refused = ToolInvocation(
                call: call,
                result: ToolExecutionResult(
                    output: .object(["error": .string(RunawayGuard.toolCallLimitMessage)]),
                    isError: true
                ),
                text: RunawayGuard.toolCallLimitMessage
            )
            _ = await journal?.write(.finished, text: refused.text, isError: true)
            return await self.end(refused, .notRun, audit, because: "the runaway guard's call limit")
        }
        defer { progress?.markFinished() }
        if let refused = await self.refuseMissingArguments(call, inputSchema, journal, audit) {
            return refused
        }
        // Decided after the guard counts the call, so a wait for the
        // user reads to the guard as a tool running, not a stall.
        let decision = await self.decide(call, effect: effect, descriptorHash: descriptorHash)
        if let decision, !decision.allowed {
            return await self.deny(call, decision, journal, audit)
        }
        // The app is going to the background (H3): start nothing new.
        // The record stays pending, so the next run reads "not run".
        if self.turnStop?.isRequested == true {
            return await self.stoppedBeforeStart(call, audit)
        }
        guard await journal?.write(.started) ?? true else {
            return await self.notRecorded(call, audit)
        }

        // A stop for the background waits for the call to report (H3).
        self.turnStop?.toolStarted()
        let execution = await self.execute(body)
        self.turnStop?.toolEnded()
        if !execution.cancelled {
            progress?.noteResult(call, result: execution.result)
        }
        let checked = await self.check(execution.rendered, of: call)
        let text = await self.bound(checked, toolName: call.name, allowance: allowance)
        // Cancelled mid-call: whether it took effect is unknown, so the
        // record stays started and the next run says so.
        if !execution.cancelled {
            _ = await journal?.write(.finished, text: text, isError: execution.result.isError)
        }
        let invocation = ToolInvocation(call: call, result: execution.result, text: text, decision: decision)
        return await self.end(invocation, execution.outcome, audit)
    }

    // MARK: Internal

    /// An open record from an earlier run on this thread for the same
    /// call, if one finished or was left running. A pending one never
    /// started, so the call may run.
    static func interrupted(matching call: ToolCall, in scope: ToolCallScope) async -> ToolCallRecord? {
        guard let ledger = scope.ledger else {
            return nil
        }
        let open = await (try? ledger.open(threadId: scope.threadId)) ?? []
        return open.last { record in
            record.runId != scope.runId && record.state != .pending && record.matches(call)
        }
    }

    /// Runs `body`, or throws `AgentError.timeout` once `timeout`
    /// passes.
    ///
    /// A task group would wait for a child that ignores cancellation
    /// before returning, so a tool stuck in a call that never checks
    /// for cancellation would hold the turn anyway. Here the tool runs
    /// in its own task: on timeout it is cancelled and left behind, and
    /// the caller moves on.
    static func run<T: Sendable>(
        _ body: @escaping @Sendable () async throws -> T,
        timeout: Duration
    ) async throws -> T {
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.start(continuation)
                let work = Task {
                    do {
                        try await race.finish(.success(body()))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    race.finish(.failure(AgentError.timeout(timeout)))
                }
                race.onFinish {
                    work.cancel()
                    timer.cancel()
                }
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    // MARK: Private

    /// What one run of a tool produced.
    private struct Execution {
        let result: ToolExecutionResult
        let rendered: String
        let cancelled: Bool
        var timedOut = false

        var outcome: ToolCallOutcome {
            if self.cancelled {
                return .cancelled
            }
            if self.timedOut {
                return .timedOut
            }
            return self.result.isError ? .failed : .succeeded
        }
    }

    /// The guardrails' verdict (G7), then the gate's decision (G3).
    /// `nil` when there is neither a gate nor a guardrail objection.
    private func decide(_ call: ToolCall, effect: ToolEffect?, descriptorHash: String?) async -> ToolGate.Decision? {
        let gate = self.scope?.gate
        let threadId = self.scope?.threadId ?? ""
        switch await self.screen(call, effect: effect) {
        case let .block(reason):
            return ToolGate.Decision(allowed: false, decider: .rule, reason: reason)
        case let .ask(reason):
            return await gate?.decide(
                call,
                effect: effect,
                descriptorHash: descriptorHash,
                mustAsk: reason,
                threadId: threadId
            ) ?? ToolGate.Decision(allowed: false, decider: .unanswered, reason: reason)
        case .allow:
            return await gate?.decide(call, effect: effect, descriptorHash: descriptorHash, threadId: threadId)
        }
    }

    /// What the guardrails make of a result before anything stores or
    /// bounds it (G7): a digest's saved copy is redacted too.
    private func check(_ text: String, of call: ToolCall) async -> String {
        guard let scope = self.scope, let guardrails = scope.guardrails else {
            return text
        }
        return await guardrails.afterToolResult(text, of: call, run: scope.guardrailRun)
    }

    /// What the run's guardrails say about `call` before the gate (G7).
    private func screen(_ call: ToolCall, effect: ToolEffect?) async -> GuardrailVerdict {
        guard let scope = self.scope, let guardrails = scope.guardrails else {
            return .allow
        }
        return await guardrails.beforeToolCall(call, effect: effect, run: scope.guardrailRun)
    }

    /// A call the gate refused: recorded as finished, never started.
    private func deny(
        _ call: ToolCall,
        _ decision: ToolGate.Decision,
        _ journal: Journal?,
        _ audit: AuditTrail?
    ) async -> ToolInvocation {
        let text = decision.decider == .parked
            ? ToolGate.parkedText(toolName: call.name)
            : ToolGate.deniedText(toolName: call.name, reason: decision.reason)
        _ = await journal?.write(.finished, text: text, isError: true)
        let denied = ToolInvocation(
            call: call,
            result: ToolExecutionResult(output: .string(text), isError: true),
            text: text,
            decision: decision
        )
        return await self.end(denied, .denied, audit)
    }

    private func notRecorded(_ call: ToolCall, _ audit: AuditTrail?) async -> ToolInvocation {
        let result = ToolExecutionResult(output: .string(Self.notRecordedText), isError: true)
        let invocation = ToolInvocation(call: call, result: result, text: Self.notRecordedText)
        return await self.end(invocation, .notRun, audit, because: "the ledger could not record it first")
    }

    /// Audits the call (G5), then tells `onInvocation`. `reason` is why
    /// a call that never reached the gate did not run.
    private func stoppedBeforeStart(_ call: ToolCall, _ audit: AuditTrail?) async -> ToolInvocation {
        let stopped = ToolInvocation(
            call: call,
            result: ToolExecutionResult(output: .object(["error": .string(Self.stoppedText)]), isError: true),
            text: Self.stoppedText
        )
        return await self.end(stopped, .notRun, audit, because: "its turn was stopping for the background")
    }

    /// A call that leaves out a required argument does not run (G1e):
    /// on device the model called a weather tool with no city at all,
    /// the tool answered for somewhere, and the model reported it.
    private func refuseMissingArguments(
        _ call: ToolCall,
        _ inputSchema: JSONSchema?,
        _ journal: Journal?,
        _ audit: AuditTrail?
    ) async -> ToolInvocation? {
        guard let inputSchema else {
            return nil
        }
        let missing = ToolFailure.missingArguments(in: call.arguments, schema: inputSchema)
        guard !missing.isEmpty else {
            return nil
        }
        let text = ToolFailure.missingArguments(missing, toolName: call.name)
        let refused = ToolInvocation(
            call: call,
            result: ToolExecutionResult(output: .object(["error": .string(text)]), isError: true),
            text: text
        )
        _ = await journal?.write(.finished, text: text, isError: true)
        return await self.end(refused, .notRun, audit, because: "missing required arguments")
    }

    private func end(
        _ invocation: ToolInvocation,
        _ outcome: ToolCallOutcome,
        _ audit: AuditTrail?,
        because reason: String? = nil
    ) async -> ToolInvocation {
        await audit?.append(invocation, outcome: outcome, notDecidedBecause: reason)
        self.onInvocation?(invocation)
        return invocation
    }

    /// Runs the tool under the timeout.
    private func execute(_ body: @escaping @Sendable () async throws -> Output) async -> Execution {
        let started = ContinuousClock.now
        do {
            switch try await Self.run(body, timeout: self.timeout) {
            case let .json(value):
                let result = ToolExecutionResult(output: value, isError: false, duration: ContinuousClock.now - started)
                return Execution(result: result, rendered: ToolFailure.render(result), cancelled: false)
            case let .text(text):
                let result = ToolExecutionResult(
                    output: .string(text),
                    isError: false,
                    duration: ContinuousClock.now - started
                )
                return Execution(result: result, rendered: text, cancelled: false)
            }
        } catch {
            let result = ToolExecutionResult(
                output: .object(["error": .string(String(describing: error))]),
                isError: true,
                duration: ContinuousClock.now - started
            )
            var timedOut = false
            if case AgentError.timeout = error {
                timedOut = true
            }
            return Execution(
                result: result,
                rendered: ToolFailure.render(result),
                cancelled: error is CancellationError,
                timedOut: timedOut
            )
        }
    }

    private func bound(_ text: String, toolName: String, allowance: ToolResultAllowance?) async -> String {
        // The reader's own pages are already bounded; digesting one
        // again would hand the model a reference to a reference.
        guard toolName != ReadToolResultTool.name else {
            return text
        }
        if let allowance {
            return await allowance.bound(text, toolName: toolName, readerAvailable: self.readerAvailable)
        }
        if let policy = self.resultPolicy {
            return await policy.bound(text, toolName: toolName, readerAvailable: self.readerAvailable)
        }
        return text
    }
}

// MARK: - Journal

/// Writes one call's record as it moves through the pipeline.
private struct Journal {
    let ledger: any ToolCallLedger
    let scope: ToolCallScope
    let call: ToolCall

    /// Whether the write landed.
    func write(_ state: ToolCallState, text: String? = nil, isError: Bool = false) async -> Bool {
        do {
            try await self.ledger.write(ToolCallRecord(
                callId: self.call.id,
                threadId: self.scope.threadId,
                runId: self.scope.runId,
                toolName: self.call.name,
                arguments: self.call.arguments,
                state: state,
                resultText: text,
                isError: isError
            ))
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Race

/// Resumes one continuation with whichever outcome comes first.
private final class Race<T: Sendable>: @unchecked Sendable {
    // MARK: Internal

    func start(_ continuation: CheckedContinuation<T, any Error>) {
        let early: Result<T, any Error>? = self.locked {
            if let outcome = self.outcome {
                return outcome
            }
            self.continuation = continuation
            return nil
        }
        if let early {
            continuation.resume(with: early)
        }
    }

    func onFinish(_ cleanup: @escaping @Sendable () -> Void) {
        let finished = self.locked {
            if self.outcome != nil {
                return true
            }
            self.cleanup = cleanup
            return false
        }
        if finished {
            cleanup()
        }
    }

    func finish(_ outcome: Result<T, any Error>) {
        let (continuation, cleanup): (CheckedContinuation<T, any Error>?, (@Sendable () -> Void)?) = self.locked {
            guard self.outcome == nil else {
                return (nil, nil)
            }
            self.outcome = outcome
            defer {
                self.continuation = nil
                self.cleanup = nil
            }
            return (self.continuation, self.cleanup)
        }
        continuation?.resume(with: outcome)
        cleanup?()
    }

    // MARK: Private

    private let lock = NSLock()
    private var outcome: Result<T, any Error>?
    private var continuation: CheckedContinuation<T, any Error>?
    private var cleanup: (@Sendable () -> Void)?

    private func locked<R>(_ body: () -> R) -> R {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}

// MARK: - AuditTrail

/// Appends one call's audit row when it ends (G5).
private struct AuditTrail {
    // MARK: Lifecycle

    init(log: any ToolAuditLog, scope: ToolCallScope, call: ToolCall, effect: ToolEffect?, descriptorHash: String?) {
        self.log = log
        self.scope = scope
        self.call = call
        self.effect = effect
        self.descriptorHash = descriptorHash
    }

    // MARK: Internal

    /// A row that cannot be written is dropped: the audit must never
    /// stop a call that already ended.
    func append(_ invocation: ToolInvocation, outcome: ToolCallOutcome, notDecidedBecause reason: String?) async {
        let decision = invocation.decision ?? reason
            .map { ToolGate.Decision(allowed: false, decider: .rule, reason: $0) }
            ?? ToolGate.Decision(allowed: true, decider: .rule, reason: Self.noGateReason)
        let elapsed = ContinuousClock.now - self.started
        let record = ToolAuditRecord(
            callId: self.call.id,
            threadId: self.scope.threadId,
            runId: self.scope.runId,
            toolName: self.call.name,
            arguments: ToolAuditRecord.bounded(self.call.arguments),
            effect: self.effect,
            decision: decision,
            outcome: outcome,
            startedAt: self.startedAt,
            durationMs: Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000),
            resultCharacters: invocation.text.count,
            descriptorHash: self.descriptorHash
        )
        try? await self.log.append(record)
    }

    // MARK: Private

    private static let noGateReason = "no gate: every call runs"

    private let log: any ToolAuditLog
    private let scope: ToolCallScope
    private let call: ToolCall
    private let effect: ToolEffect?
    private let descriptorHash: String?
    private let startedAt = Date()
    private let started = ContinuousClock.now
}
