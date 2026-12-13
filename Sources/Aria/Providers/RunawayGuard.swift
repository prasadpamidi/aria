import Foundation

// MARK: - RunawayGuard

/// Retries a model turn that has gone silent, before it costs the turn.
///
/// On the 4,096-token on-device model about one tool turn in six never
/// produces anything: no text and no tool call, for 70–90 s, until the
/// session fails with `exceededContextWindowSize` from a start of under
/// 700 tokens (S15b). Generation runs away somewhere the caller cannot
/// see or cap (the reply cap does not reach it), and the same request
/// answers in a few seconds when sent again. With no tools offered it
/// has not been seen at all.
///
/// The guard watches each attempt until it makes *progress*: visible
/// text, a tool call, or a mark from inside a tool the session runs
/// itself. An attempt that stays silent past `silenceLimit`, or fails
/// with `contextWindowExceeded` before making progress, is abandoned
/// and the request sent again: `retriesWithTools` more times as it
/// was, then once with no tools, so the person gets an answer rather
/// than an error.
///
/// Only an attempt that has shown nothing and run no tool is retried.
/// Once progress is made the attempt is committed: what it held back
/// is released and every later event passes straight through, errors
/// included. A tool has side effects, and text on screen cannot be
/// taken back.
public struct RunawayGuard: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - silenceLimit: How long an attempt may go without progress.
    ///     Long enough for a slow first token on a hot phone; far
    ///     shorter than a runaway, which on device fails at 70–90 s.
    ///   - retriesWithTools: Attempts sent again unchanged after the
    ///     first one runs away.
    ///   - fallsBackWithoutTools: After those, send the request once
    ///     more with no tools offered.
    ///   - report: Told how every attempt ended, for diagnostics.
    public init(
        silenceLimit: Duration = .seconds(30),
        retriesWithTools: Int = 1,
        fallsBackWithoutTools: Bool = true,
        report: (@Sendable (AttemptReport) -> Void)? = nil
    ) {
        self.silenceLimit = silenceLimit
        self.retriesWithTools = max(0, retriesWithTools)
        self.fallsBackWithoutTools = fallsBackWithoutTools
        self.report = report
    }

    // MARK: Public

    /// One attempt at the request.
    public enum Attempt: Sendable, Equatable {
        /// The request as given; `0` is the first try.
        case withTools(retry: Int)
        /// The last resort: the same messages, no tools offered.
        case withoutTools
    }

    /// Why an attempt was abandoned.
    public struct Retry: Sendable, Equatable {
        public let abandoned: Attempt
        public let next: Attempt
        /// `true` when the attempt went silent past the limit, `false`
        /// when it failed with `contextWindowExceeded` first.
        public let silent: Bool
    }

    /// How one attempt ended.
    public struct AttemptReport: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            /// Made progress and was released; `by` names what showed
            /// first (`text`, `toolCallStart`, `toolCallExecuted`, `mark`).
            case committed(by: String)
            /// Ended normally without ever making progress.
            case finishedSilent
            /// Cut short at the silence limit.
            case abandonedSilent
            /// Failed with `contextWindowExceeded` before progress.
            case abandonedOverflow
            /// Failed with another error before progress, which is passed on.
            case failed(String)
        }

        public let attempt: Attempt
        public let outcome: Outcome
        /// From the attempt's start to its end.
        public let elapsed: Duration
        /// From the attempt's start to its first progress, if any.
        public let firstProgress: Duration?
    }

    /// Lets code that runs inside an attempt — a tool the model's own
    /// session calls — report progress the event stream does not show.
    public final class Progress: @unchecked Sendable {
        // MARK: Public

        /// The attempt is making progress: a tool has been called.
        public func mark() {
            self.lock.lock()
            self.marked = true
            self.lock.unlock()
        }

        // MARK: Internal

        var isMarked: Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.marked
        }

        // MARK: Private

        private let lock = NSLock()
        private var marked = false
    }

    /// No retries: every attempt passes straight through.
    public static let off = RunawayGuard(retriesWithTools: 0, fallsBackWithoutTools: false)

    public let silenceLimit: Duration
    public let retriesWithTools: Int
    public let fallsBackWithoutTools: Bool
    public let report: (@Sendable (AttemptReport) -> Void)?

    /// The attempts this guard makes, in order.
    public var attempts: [Attempt] {
        let withTools = (0...self.retriesWithTools).map { Attempt.withTools(retry: $0) }
        return withTools + (self.fallsBackWithoutTools ? [.withoutTools] : [])
    }

    /// Run `attempt` under the guard.
    ///
    /// - Parameters:
    ///   - offersTools: `false` when the request offers no tools; the
    ///     request is then sent once with no guard, since there is
    ///     nothing different to fall back to and no runaway has been
    ///     seen without tools.
    ///   - onRetry: Told each time an attempt is abandoned.
    ///   - attempt: Starts one attempt. `Progress` is that attempt's
    ///     own; mark it from inside tools the provider runs itself.
    public func stream(
        offersTools: Bool = true,
        onRetry: (@Sendable (Retry) -> Void)? = nil,
        attempt: @escaping @Sendable (Attempt, Progress) -> AsyncThrowingStream<ProviderEvent, any Error>
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let attempts = offersTools ? self.attempts : [.withTools(retry: 0)]
        let limit = self.silenceLimit
        let report = self.report
        return AsyncThrowingStream { continuation in
            let task = Task {
                await Self.drive(
                    attempts: attempts,
                    silenceLimit: limit,
                    report: report,
                    onRetry: onRetry,
                    attempt: attempt,
                    continuation: continuation
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    /// How one attempt ended.
    private enum Ending {
        /// Committed and streamed through, or ended without progress
        /// and released: either way the turn is over. The stream is
        /// finished, with `error` if any, after the attempt is reported.
        case finished(error: (any Error)?)
        /// Abandoned before progress; try the next attempt.
        case abandoned(silent: Bool)
    }

    /// Shared between an attempt's reader and its watchdog.
    private final class Watch: @unchecked Sendable {
        // MARK: Lifecycle

        init(progress: Progress) {
            self.progress = progress
        }

        // MARK: Internal

        let started = ContinuousClock.now

        let progress: Progress

        /// `true` once text or a tool call was seen, or a tool marked
        /// progress. Stays true.
        var hasProgressed: Bool {
            self.lock.lock()
            let seen = self.seen
            self.lock.unlock()
            return seen || self.progress.isMarked
        }

        var timedOut: Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.expired
        }

        /// What showed first, and when.
        var first: (kind: String, at: Duration)? {
            self.lock.lock()
            defer { self.lock.unlock() }
            guard let firstKind = self.firstKind, let firstAt = self.firstAt else {
                return nil
            }
            return (firstKind, firstAt)
        }

        /// Record progress the reader saw. `false` when the watchdog
        /// expired the attempt first, so nothing is released.
        func see(_ kind: String) -> Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.expired else {
                return false
            }
            if !self.seen {
                self.firstKind = kind
                self.firstAt = ContinuousClock.now - self.started
            }
            self.seen = true
            return true
        }

        /// Called by the watchdog: expire unless progress was made.
        func expireIfSilent() -> Bool {
            let marked = self.progress.isMarked
            self.lock.lock()
            defer { self.lock.unlock() }
            guard !self.seen, !marked else {
                return false
            }
            self.expired = true
            return true
        }

        // MARK: Private

        private let lock = NSLock()
        private var seen = false
        private var expired = false
        private var firstKind: String?
        private var firstAt: Duration?
    }

    private static func drive(
        attempts: [Attempt],
        silenceLimit: Duration,
        report: (@Sendable (AttemptReport) -> Void)?,
        onRetry: (@Sendable (Retry) -> Void)?,
        attempt: @escaping @Sendable (Attempt, Progress) -> AsyncThrowingStream<ProviderEvent, any Error>,
        continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
    ) async {
        for (index, current) in attempts.enumerated() {
            let isLast = index == attempts.count - 1
            let ending = await Self.run(
                current,
                // The last attempt has nothing to fall back to, so it
                // gets no deadline: waiting it out is the only option.
                silenceLimit: isLast ? nil : silenceLimit,
                guarded: !isLast,
                report: report,
                attempt: attempt,
                continuation: continuation
            )
            switch ending {
            case let .finished(error):
                continuation.finish(throwing: error)
                return
            case let .abandoned(silent):
                if Task.isCancelled {
                    continuation.finish(throwing: AgentError.cancelled)
                    return
                }
                onRetry?(Retry(abandoned: current, next: attempts[index + 1], silent: silent))
            }
        }
    }

    /// Read one attempt, holding events back until it makes progress.
    private static func run(
        _ current: Attempt,
        silenceLimit: Duration?,
        guarded: Bool,
        report: (@Sendable (AttemptReport) -> Void)?,
        attempt: @escaping @Sendable (Attempt, Progress) -> AsyncThrowingStream<ProviderEvent, any Error>,
        continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
    ) async -> Ending {
        let watch = Watch(progress: Progress())
        let reader = Task {
            await Self.read(current, guarded: guarded, watch: watch, attempt: attempt, continuation: continuation)
        }
        var watchdog: Task<Void, Never>?
        if let silenceLimit {
            watchdog = Task {
                try? await Task.sleep(for: silenceLimit)
                if !Task.isCancelled, watch.expireIfSilent() {
                    reader.cancel()
                }
            }
        }
        let (ending, outcome) = await withTaskCancellationHandler {
            await reader.value
        } onCancel: {
            reader.cancel()
        }
        watchdog?.cancel()
        report?(AttemptReport(
            attempt: current,
            outcome: outcome,
            elapsed: ContinuousClock.now - watch.started,
            firstProgress: watch.first?.at
        ))
        return ending
    }

    /// The reader side of `run`: consume the attempt, commit it on
    /// progress, and say how it ended.
    private static func read(
        _ current: Attempt,
        guarded: Bool,
        watch: Watch,
        attempt: @Sendable (Attempt, Progress) -> AsyncThrowingStream<ProviderEvent, any Error>,
        continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
    ) async -> (Ending, AttemptReport.Outcome) {
        var held: [ProviderEvent] = []
        var committed = !guarded
        func commit() {
            committed = true
            for event in held {
                continuation.yield(event)
            }
            held.removeAll()
        }
        func committedBy() -> AttemptReport.Outcome {
            if let first = watch.first {
                return .committed(by: first.kind)
            }
            return watch.progress.isMarked ? .committed(by: "mark") : .finishedSilent
        }
        do {
            for try await event in attempt(current, watch.progress) {
                if committed {
                    _ = Self.progressKind(event).map { watch.see($0) }
                    continuation.yield(event)
                    continue
                }
                held.append(event)
                let kind = Self.progressKind(event) ?? (watch.progress.isMarked ? "mark" : nil)
                if let kind, watch.see(kind) {
                    commit()
                }
            }
        } catch {
            if watch.timedOut {
                return (.abandoned(silent: true), .abandonedSilent)
            }
            if !committed, !watch.hasProgressed, Self.isRunaway(error) {
                return (.abandoned(silent: false), .abandonedOverflow)
            }
            let outcome = watch.hasProgressed ? committedBy() : .failed(String(describing: error))
            commit()
            return (.finished(error: error), outcome)
        }
        if watch.timedOut {
            return (.abandoned(silent: true), .abandonedSilent)
        }
        let outcome = committedBy()
        commit()
        return (.finished(error: nil), outcome)
    }

    /// Text someone can read, or a tool call: what kind, or `nil`.
    private static func progressKind(_ event: ProviderEvent) -> String? {
        switch event {
        case let .textDelta(chunk):
            chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : "text"
        case .toolCallStart:
            "toolCallStart"
        case .toolCallExecuted:
            "toolCallExecuted"
        default:
            nil
        }
    }

    /// The failure a runaway ends in when it is not cut short first.
    private static func isRunaway(_ error: any Error) -> Bool {
        if case let .providerRejected(failure) = error as? AgentError {
            return failure.kind == .contextWindowExceeded
        }
        return false
    }
}

// MARK: - RunawayGuardedProvider

/// `base` with a `RunawayGuard` in front: a silent attempt is sent
/// again, then once with no tools.
///
/// For providers whose tool calls come back as events
/// (`toolCallStart`), which is how the guard sees progress.
/// `FoundationModelsProvider` runs tools inside its own session and
/// guards itself, marking progress from inside each tool; don't wrap
/// it in this as well.
public struct RunawayGuardedProvider: LLMProvider {
    // MARK: Lifecycle

    public init(
        _ base: any LLMProvider,
        guard runawayGuard: RunawayGuard = RunawayGuard(),
        onRetry: (@Sendable (RunawayGuard.Retry) -> Void)? = nil
    ) {
        self.base = base
        self.runawayGuard = runawayGuard
        self.onRetry = onRetry
    }

    // MARK: Public

    public var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    public func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let base = self.base
        return self.runawayGuard.stream(offersTools: !tools.isEmpty, onRetry: self.onRetry) { attempt, _ in
            base.stream(messages: messages, tools: attempt == .withoutTools ? [] : tools, options: options)
        }
    }

    public func stream(
        messages: [Message],
        executableTools: [AnyTool],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let base = self.base
        return self.runawayGuard.stream(offersTools: !executableTools.isEmpty, onRetry: self.onRetry) { attempt, _ in
            base.stream(
                messages: messages,
                executableTools: attempt == .withoutTools ? [] : executableTools,
                options: options
            )
        }
    }

    // MARK: Private

    private let base: any LLMProvider
    private let runawayGuard: RunawayGuard
    private let onRetry: (@Sendable (RunawayGuard.Retry) -> Void)?
}
