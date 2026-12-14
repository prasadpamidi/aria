import Foundation

// MARK: - AttemptOutcome

/// What one tier produced, judged after the fact.
///
/// Escalation is decided from a completed attempt rather than from a
/// prediction about the incoming request. Predicting "is this turn hard
/// enough to need a bigger model?" is roughly as hard as the turn
/// itself, and the component available to make that prediction cheaply
/// is the small model we already don't trust. Observing that an attempt
/// produced nothing, threw, or named a tool that doesn't exist requires
/// no judgement at all.
public struct AttemptOutcome: Sendable {
    // MARK: Lifecycle

    public init(
        text: String,
        toolCalls: [ToolCall],
        knownToolNames: Set<String>,
        finishReason: FinishReason?,
        error: (any Error)?,
        emittedVisibleOutput: Bool,
        tierIndex: Int
    ) {
        self.text = text
        self.toolCalls = toolCalls
        self.knownToolNames = knownToolNames
        self.finishReason = finishReason
        self.error = error
        self.emittedVisibleOutput = emittedVisibleOutput
        self.tierIndex = tierIndex
    }

    // MARK: Public

    /// Everything the attempt produced as visible text.
    public let text: String

    /// Tool calls the attempt requested or executed.
    public let toolCalls: [ToolCall]

    /// Tools that were actually offered, so a policy can spot a call
    /// naming something that was never registered.
    public let knownToolNames: Set<String>

    public let finishReason: FinishReason?
    public let error: (any Error)?

    /// `true` once any non-whitespace text reached the consumer.
    ///
    /// When this is `true` the attempt is already on screen and can no
    /// longer be retried — see `TieredLLMProvider` for why the window
    /// closes here.
    public let emittedVisibleOutput: Bool

    /// Position of the tier that produced this, counting from zero.
    public let tierIndex: Int

    /// `true` when the attempt produced no usable result of any kind.
    public var isEmpty: Bool {
        self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && self.toolCalls.isEmpty
    }

    /// Tool calls naming something that was never offered.
    public var unknownToolCalls: [ToolCall] {
        self.toolCalls.filter { !self.knownToolNames.contains($0.name) }
    }
}

// MARK: - EscalationPolicy

/// Decides whether a completed attempt should be retried on a stronger
/// tier.
public protocol EscalationPolicy: Sendable {
    func shouldEscalate(_ outcome: AttemptOutcome) -> Bool
}

// MARK: - DefaultEscalationPolicy

/// Escalates only on unambiguous failure.
///
/// Deliberately conservative. Every trigger here is a fact about the
/// attempt, not an opinion about its quality — a policy that tried to
/// judge whether an answer was *good* would need a model to do it, and
/// would escalate on taste rather than on failure.
public struct DefaultEscalationPolicy: EscalationPolicy {
    // MARK: Lifecycle

    public init(
        escalateOnError: Bool = true,
        escalateOnEmpty: Bool = true,
        escalateOnUnknownTool: Bool = true
    ) {
        self.escalateOnError = escalateOnError
        self.escalateOnEmpty = escalateOnEmpty
        self.escalateOnUnknownTool = escalateOnUnknownTool
    }

    // MARK: Public

    public func shouldEscalate(_ outcome: AttemptOutcome) -> Bool {
        // An attempt already on screen cannot be retracted, whatever
        // else is wrong with it.
        guard !outcome.emittedVisibleOutput else {
            return false
        }
        if self.escalateOnError, outcome.error != nil {
            return true
        }
        if self.escalateOnEmpty, outcome.isEmpty {
            return true
        }
        // Small models hallucinate tool names readily. The call cannot
        // be dispatched, so the turn is lost either way — retrying it
        // on a stronger tier costs only latency.
        if self.escalateOnUnknownTool, !outcome.unknownToolCalls.isEmpty {
            return true
        }
        return false
    }

    // MARK: Private

    private let escalateOnError: Bool
    private let escalateOnEmpty: Bool
    private let escalateOnUnknownTool: Bool
}

// MARK: - OutageEscalationPolicy

/// Moves to the next tier only when the model could not serve the
/// request: rate limited, out of quota, offline, the service down,
/// unavailable or timed out (`ProviderFailureKind.isOutage`; A2).
///
/// For a ladder that puts a server model first and the on-device model
/// behind it, such as Private Cloud Compute then `SystemLanguageModel`.
/// An empty or odd answer from the server model is still its answer: the
/// on-device model is the weaker one, and asking it again would trade a
/// good model's reply for a worse one. Its limits move with server load,
/// so the error, not a check made beforehand, decides.
public struct OutageEscalationPolicy: EscalationPolicy {
    // MARK: Lifecycle

    /// - Parameter escalatesOnUnclassified: Also move on when the failure
    ///   has no category (`ProviderFailureKind.unknown`, or not an
    ///   `AgentError` at all). Nothing was shown, so asking the fallback
    ///   costs only time; on the Mac, a refusal the mapper didn't know
    ///   (Private Cloud Compute without its entitlement) failed 28 of 30
    ///   turns that the on-device model could have answered.
    public init(escalatesOnUnclassified: Bool = true) {
        self.escalatesOnUnclassified = escalatesOnUnclassified
    }

    // MARK: Public

    public func shouldEscalate(_ outcome: AttemptOutcome) -> Bool {
        guard !outcome.emittedVisibleOutput, let error = outcome.error else {
            return false
        }
        guard let kind = (error as? AgentError)?.providerFailure?.kind else {
            return self.escalatesOnUnclassified && !(error is CancellationError) && (error as? AgentError) != .cancelled
        }
        return kind.isOutage || (self.escalatesOnUnclassified && kind == .unknown)
    }

    // MARK: Private

    private let escalatesOnUnclassified: Bool
}

// MARK: - ProviderCooldown

/// Tiers to pass over for a while after they said they are out of quota
/// or rate limited (A2).
///
/// Without it every turn pays for a failed request to the server model
/// before the fallback answers. A tier is skipped until the time the
/// failure gave (`ProviderFailure.retryAfter`), or for
/// `defaultDuration` when it gave none. Held by the app across turns,
/// since a ladder is often built per send.
public final class ProviderCooldown: @unchecked Sendable {
    // MARK: Lifecycle

    public init(
        defaultDuration: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.defaultDuration = defaultDuration
        self.now = now
    }

    // MARK: Public

    /// Failures that start a cooldown: out of quota, rate limited, or the
    /// model unavailable to this app (not eligible, not ready, or the
    /// service refusing its sessions). A network failure or an outage
    /// doesn't: the next request may well go through.
    public static let coolingKinds: Set<ProviderFailureKind> = [.quotaExceeded, .rateLimited, .providerUnavailable]

    /// Whether `tier` is being passed over now.
    public func isCoolingDown(_ tier: Int) -> Bool {
        let now = self.now()
        return self.lock.withLock {
            guard let until = self.until[tier] else {
                return false
            }
            if until <= now {
                self.until[tier] = nil
                return false
            }
            return true
        }
    }

    /// Note `tier`'s failure; one in `coolingKinds` starts its cooldown.
    public func record(_ error: any Error, tier: Int) {
        guard let failure = (error as? AgentError)?.providerFailure,
              Self.coolingKinds.contains(failure.kind) else {
            return
        }
        let now = self.now()
        let until = failure.retryAfter.flatMap { $0 > now ? $0 : nil } ?? now.addingTimeInterval(self.defaultDuration)
        self.lock.withLock { self.until[tier] = until }
    }

    // MARK: Private

    private let defaultDuration: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var until: [Int: Date] = [:]
}

// MARK: - TieredLLMProvider

/// Runs the cheapest capable model first and retries upward on failure.
///
/// A decorator, so `Agent`, `AgentStep`, and every existing consumer
/// need no changes — it is simply an `LLMProvider` that happens to have
/// several inside it.
///
/// **Capabilities are the intersection across tiers, not tier 0's.**
/// A request is assembled once and may be sent to any tier, so it must
/// be valid for all of them: the smallest context window, and only the
/// features every tier supports.
///
/// An earlier version reported tier 0's, reasoning that a context
/// fitting a small model always fits a larger one. That is false.
/// Ladders are ordered by *capability*, and capability does not imply
/// context length — Apple's on-device model is stronger than a 1.2B at
/// instruction-following while offering a 4,096-token window against
/// that model's 6,144. Escalating upward moved downward in context, and
/// requests budgeted for tier 0 were refused by tier 1 with
/// `exceededContextWindowSize`.
///
/// **The streaming boundary.** Judging an attempt needs its outcome;
/// feeling responsive needs streaming. Events are therefore buffered
/// until either non-whitespace text appears — at which point everything
/// flushes and the tier is committed to irrevocably — or the attempt
/// ends having shown nothing, in which case the policy may retry with
/// nothing to retract.
///
/// That boundary is more useful than it first appears, because the
/// failures worth escalating on fall inside it: a provider that threw,
/// an empty completion, and — most importantly — tool-call-only turns,
/// which emit no visible text by construction and so stay inspectable
/// for their entire duration. Tool calling is where small models fail
/// hardest, and it is precisely where escalation is free.
///
/// **Tools a tier already ran are not run again (A2).** A tier that runs
/// tools in its own session (FoundationModels, Private Cloud Compute)
/// can fail after a call took effect. The next tier is then asked to
/// answer from those results (`RunawayGuard.answerMessages(_:from:)`),
/// and the calls and results reach the consumer once, so they are saved
/// with the turn. Sent the request unchanged it would ask for the same
/// email to be sent twice.
///
/// Known limit: degenerate repetition begins *after* the first token
/// and so falls outside the window. Catching it would require aborting
/// mid-stream and having the consumer discard partial output.
public struct TieredLLMProvider: LLMProvider {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - tiers: Providers ordered cheapest first. An empty array is
    ///     rejected; a single entry behaves exactly like that provider.
    ///   - policy: Decides retries. Defaults to unambiguous failures.
    ///   - validateBeforeYield: Buffer the whole attempt before
    ///     emitting anything, so the policy sees complete output even
    ///     when the attempt produced visible text.
    ///
    ///     For work with no UI attached — structured extraction, a
    ///     classification step — there is no partial output to protect,
    ///     so the streaming boundary buys nothing and full validation
    ///     is strictly better. Leave it off for visible chat, where it
    ///     would trade away first-token latency, which is most of the
    ///     perceived speed of an on-device model.
    ///   - onEscalation: Notified when a tier is abandoned. Escalation
    ///     rate is a diagnostic in its own right: a tier 0 that
    ///     escalates on most turns is the wrong default model, and
    ///     silently paying double latency hides that rather than
    ///     fixing it.
    public init(
        tiers: [any LLMProvider],
        policy: any EscalationPolicy = DefaultEscalationPolicy(),
        validateBeforeYield: Bool = false,
        cooldown: ProviderCooldown? = nil,
        fittingEachTier counter: (any TokenCounter)? = nil,
        onEscalation: (@Sendable (AttemptOutcome) -> Void)? = nil
    ) {
        precondition(!tiers.isEmpty, "TieredLLMProvider requires at least one tier")
        self.tiers = tiers
        self.policy = policy
        self.validateBeforeYield = validateBeforeYield
        self.cooldown = cooldown
        self.fittingCounter = counter
        self.onEscalation = onEscalation
    }

    // MARK: Public

    /// The conservative intersection across every tier.
    ///
    /// A request is assembled once and may be sent to any tier, so it
    /// has to be valid for all of them: the smallest context window,
    /// and only the features every tier supports.
    ///
    /// This corrects an earlier assumption that tier 0's numbers were
    /// sufficient, on the reasoning that a context fitting a small
    /// model always fits a larger one. Escalation ladders are ordered
    /// by *capability*, and capability does not imply context length.
    /// Apple's on-device model is the counterexample that broke it:
    /// stronger than a 1.2B at instruction-following, with a 4,096
    /// window against that model's 6,144. Escalating upward moved
    /// downward in context, and a request budgeted for tier 0 was
    /// refused by tier 1 with `exceededContextWindowSize`.
    ///
    /// With `fittingEachTier`, the first tier's own capabilities instead:
    /// requests are built for its window, and each later tier is sent the
    /// request cut to fit its own (`fitted(_:to:options:)`; A3).
    public var capabilities: ProviderCapabilities {
        if self.fittingCounter != nil {
            return self.tiers[0].capabilities
        }
        let all = self.tiers.map(\.capabilities)
        // Identity stays the primary's — this is that model, with
        // fallbacks, not a different model.
        let primary = all[0]
        return ProviderCapabilities(
            modelIdentifier: primary.modelIdentifier,
            supportsStreaming: all.allSatisfy(\.supportsStreaming),
            supportsToolUse: all.allSatisfy(\.supportsToolUse),
            supportsParallelToolCalls: all.allSatisfy(\.supportsParallelToolCalls),
            supportsVision: all.allSatisfy(\.supportsVision),
            supportsAudio: all.allSatisfy(\.supportsAudio),
            supportsStructuredOutput: all.allSatisfy(\.supportsStructuredOutput),
            supportsSystemPrompt: all.allSatisfy(\.supportsSystemPrompt),
            maxContextTokens: Self.smallestWindow(all, \.maxContextTokens),
            usableContextTokens: Self.smallestWindow(all, \.usableContextTokens)
        )
    }

    /// A server model with an on-device fallback (A2): `primary` answers
    /// unless it is out of quota, rate limited, offline or down, and
    /// then `fallback` answers the same turn. After a quota or rate
    /// limit `primary` is passed over until it said it would be back
    /// (`cooldown`).
    public static func withFallback(
        primary: any LLMProvider,
        fallback: any LLMProvider,
        cooldown: ProviderCooldown? = nil,
        fittingEachTier counter: (any TokenCounter)? = nil,
        onEscalation: (@Sendable (AttemptOutcome) -> Void)? = nil
    ) -> Self {
        Self(
            tiers: [primary, fallback],
            policy: OutageEscalationPolicy(),
            cooldown: cooldown,
            fittingEachTier: counter,
            onEscalation: onEscalation
        )
    }

    public func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let names = Set(tools.map(\.name))
        return self.runTiers(knownToolNames: names) { tier, carried in
            tier.stream(
                messages: self.fitted(Self.messages(messages, carrying: carried), to: tier, options: options),
                tools: tools,
                options: options
            )
        }
    }

    /// Forwarded so tiers that resolve tools inside their own session —
    /// `FoundationModelsProvider` among them — keep doing so when
    /// wrapped, instead of silently degrading to definition-only
    /// streaming.
    public func stream(
        messages: [Message],
        executableTools: [AnyTool],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let names = Set(executableTools.map(\.name))
        return self.runTiers(knownToolNames: names) { tier, carried in
            tier.stream(
                messages: self.fitted(Self.messages(messages, carrying: carried), to: tier, options: options),
                executableTools: executableTools,
                options: options
            )
        }
    }

    // MARK: Internal

    typealias Attempt = @Sendable (any LLMProvider, [RunawayGuard.ExecutedCall])
        -> AsyncThrowingStream<ProviderEvent, any Error>

    /// Room kept for the reply when a request is cut to a tier's window
    /// and the options set no reply cap: what Avyra holds back on device.
    static let fittingReplyReserve = 768

    /// `messages` as `tier` can take them (A3): unchanged, or, when
    /// fitting each tier and the request built for a larger window won't
    /// fit this one with room for the reply, without its oldest whole
    /// turns (`ConversationTurns.trim`).
    func fitted(_ messages: [Message], to tier: any LLMProvider, options: GenerationOptions) -> [Message] {
        guard let counter = self.fittingCounter,
              let window = tier.capabilities.effectiveContextTokens else {
            return messages
        }
        let limit = window - (options.maxTokens ?? Self.fittingReplyReserve) - counter.perRequestTokens
        return ConversationTurns.trim(messages, cost: counter.count(message:)) { _, tokens in
            tokens <= limit
        }.messages
    }

    // MARK: Private

    /// Accumulates one attempt while deciding whether it can still be
    /// retried.
    private struct AttemptBuffer {
        var events: [ProviderEvent] = []
        var text = ""
        var toolCalls: [ToolCall] = []
        var finishReason: FinishReason?
        var committed = false

        /// Tools this attempt, or an abandoned tier before it, ran.
        var executed: [RunawayGuard.ExecutedCall] {
            self.events.compactMap { event in
                if case let .toolCallExecuted(call, result) = event {
                    return RunawayGuard.ExecutedCall(call: call, result: result)
                }
                return nil
            }
        }

        /// `true` once non-whitespace text has been seen. Whitespace
        /// alone does not close the window — a model that emits a
        /// newline and stops has still shown the user nothing.
        mutating func absorb(_ event: ProviderEvent) -> Bool {
            self.events.append(event)
            switch event {
            case let .textDelta(chunk):
                self.text += chunk
                return !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case let .toolCallStart(call):
                self.toolCalls.append(call)
            case let .toolCallExecuted(call, _):
                self.toolCalls.append(call)
            case let .messageStop(reason):
                self.finishReason = reason
            default:
                break
            }
            return false
        }
    }

    private let tiers: [any LLMProvider]
    private let policy: any EscalationPolicy
    private let validateBeforeYield: Bool
    private let cooldown: ProviderCooldown?
    private let fittingCounter: (any TokenCounter)?
    private let onEscalation: (@Sendable (AttemptOutcome) -> Void)?

    /// Smallest declared window, ignoring tiers that declare none.
    ///
    /// A tier reporting `nil` is saying "unknown", not "unlimited" —
    /// but it cannot constrain a bound it never stated, so it is
    /// skipped. When no tier declares a window the answer is `nil`,
    /// and the caller falls back to its own conservative default.
    private static func smallestWindow(
        _ capabilities: [ProviderCapabilities],
        _ keyPath: KeyPath<ProviderCapabilities, Int?>
    ) -> Int? {
        capabilities.compactMap { $0[keyPath: keyPath] }.min()
    }

    /// The request for a tier: unchanged, or, once an abandoned tier
    /// ran tools, asking for an answer from their results.
    private static func messages(_ messages: [Message], carrying carried: [RunawayGuard.ExecutedCall]) -> [Message] {
        carried.isEmpty ? messages : RunawayGuard.answerMessages(messages, from: carried)
    }

    private func runTiers(
        knownToolNames: Set<String>,
        attempt: @escaping Attempt
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.driveTiers(
                    knownToolNames: knownToolNames,
                    attempt: attempt,
                    continuation: continuation
                )
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Walk the ladder until a tier is accepted or the tiers run out.
    private func driveTiers(
        knownToolNames: Set<String>,
        attempt: Attempt,
        continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
    ) async {
        // Calls an abandoned tier ran, as events: reported once, ahead
        // of the tier that answers.
        var carried: [ProviderEvent] = []
        for (index, tier) in self.tiers.enumerated() {
            let isLastTier = index == self.tiers.count - 1
            if !isLastTier, self.cooldown?.isCoolingDown(index) == true {
                continue
            }
            let (buffer, caught) = await self.runAttempt(
                on: tier,
                carrying: carried,
                attempt: attempt,
                continuation: continuation
            )
            if let caught {
                self.cooldown?.record(caught, tier: index)
            }

            // Already on screen: the attempt stands, error and all.
            // Retrying now would retract text the user has read.
            if buffer.committed {
                continuation.finish(throwing: caught)
                return
            }

            let outcome = AttemptOutcome(
                text: buffer.text,
                toolCalls: buffer.toolCalls,
                knownToolNames: knownToolNames,
                finishReason: buffer.finishReason,
                error: caught,
                emittedVisibleOutput: false,
                tierIndex: index
            )

            if !isLastTier, self.policy.shouldEscalate(outcome) {
                self.onEscalation?(outcome)
                carried = buffer.executed.map { .toolCallExecuted(call: $0.call, result: $0.result) }
                continue
            }

            // Accepted, or nothing better to try: release what was
            // held back.
            for buffered in buffer.events {
                continuation.yield(buffered)
            }
            continuation.finish(throwing: caught)
            return
        }
        continuation.finish()
    }

    /// Consume one tier's stream, holding events back until the tier is
    /// committed to.
    private func runAttempt(
        on tier: any LLMProvider,
        carrying carried: [ProviderEvent],
        attempt: Attempt,
        continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
    ) async -> (AttemptBuffer, (any Error)?) {
        var buffer = AttemptBuffer(events: carried)
        let executed = buffer.executed
        do {
            for try await event in attempt(tier, executed) {
                let becameVisible = buffer.absorb(event)
                if buffer.committed {
                    continuation.yield(event)
                    continue
                }
                // Committing on first visible text keeps streaming
                // intact; everything buffered so far flushes in order.
                if becameVisible, !self.validateBeforeYield {
                    buffer.committed = true
                    for buffered in buffer.events {
                        continuation.yield(buffered)
                    }
                }
            }
        } catch {
            return (buffer, error)
        }
        return (buffer, nil)
    }
}
