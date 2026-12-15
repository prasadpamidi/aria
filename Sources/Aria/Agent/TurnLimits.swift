import Foundation

// MARK: - TurnLimits

/// What one turn may spend before it must answer (D1).
///
/// A turn is one `Agent.stream` call: the user's message and every
/// model call and tool call it takes to answer it. When a limit is
/// reached the agent does not stop with an error or with nothing to
/// show. It makes one last model call with no tools offered and a note
/// that says the turn is out of budget, so the model answers from what
/// it already has. If that call produces no text either, the turn
/// answers with `fallbackAnswer`.
///
/// Limits:
/// - `modelCalls`: model calls in the turn, the hidden ones
///   (summaries, fact extraction, validation; see
///   `TurnBudget.admitHidden(_:)`) included. The last one is kept for
///   the answer. `nil` leaves only `AgentConfig.maxSteps`.
/// - `hiddenCalls`: of those, the hidden ones; `nil` leaves them to
///   `modelCalls`.
/// - `hiddenCallsBeforeAnswer`: of the hidden ones, those that may run
///   before the answer, while the user waits (M5).
/// - `outputTokensPerCall`: caps `GenerationOptions.maxTokens` on
///   every call.
/// - `outputTokens`: output tokens across the turn. Once spent, the
///   next call is the wrap-up, capped at `wrapUpTokens`.
/// - `wallClock`: checked between steps. A step in progress finishes;
///   its own guards (the tool timeout, `RunawayGuard`) bound it, so
///   this is the backstop behind them, not a stopwatch that cuts a
///   tool off mid-call.
/// - `repeatedFailures`: when the model's last this-many tool calls
///   all failed with the same tool name, a made-up one included
///   (R2b), the next call is the wrap-up instead of another attempt.
///
/// `AgentConfig.maxSteps` stays the hard ceiling; its last step is
/// always a wrap-up.
public struct TurnLimits: Sendable, Equatable {
    // MARK: Lifecycle

    public init(
        modelCalls: Int? = nil,
        hiddenCalls: Int? = nil,
        hiddenCallsBeforeAnswer: Int? = nil,
        deferredHiddenCalls: Set<String> = [],
        outputTokensPerCall: Int? = nil,
        outputTokens: Int? = nil,
        wallClock: Duration? = nil,
        repeatedFailures: Int? = 2,
        overflowRetries: Int = 1,
        wrapUpTokens: Int = 256,
        fallbackAnswer: String = TurnLimits.defaultFallbackAnswer
    ) {
        self.modelCalls = modelCalls.map { max(1, $0) }
        self.hiddenCalls = hiddenCalls.map { max(0, $0) }
        self.hiddenCallsBeforeAnswer = hiddenCallsBeforeAnswer.map { max(0, $0) }
        self.deferredHiddenCalls = deferredHiddenCalls
        self.outputTokensPerCall = outputTokensPerCall.map { max(1, $0) }
        self.outputTokens = outputTokens.map { max(1, $0) }
        self.wallClock = wallClock
        self.repeatedFailures = repeatedFailures.map { max(1, $0) }
        self.overflowRetries = max(0, overflowRetries)
        self.wrapUpTokens = max(1, wrapUpTokens)
        self.fallbackAnswer = fallbackAnswer
    }

    // MARK: Public

    /// What a turn answers when even its wrap-up call said nothing.
    public static let defaultFallbackAnswer =
        "I had to stop before finishing this one. Ask me again, maybe in smaller steps, and I'll pick it up."

    /// The note the wrap-up call carries in its system message.
    public static let wrapUpNote = """
    This turn has used its budget. Do not call tools. Answer the user now from what you already have, \
    and say briefly what you could not finish.
    """

    /// Only the step ceiling and the repeat-offender rule: what an
    /// agent gets when it sets nothing.
    public static let standard = TurnLimits()

    /// Sized for a phone running the on-device model: eight model calls
    /// a turn, a reply cap of 768 tokens per call, and a turn that should
    /// answer within a minute and a half. At most two of the calls are
    /// hidden, and only one runs before the answer, where the user
    /// waits for it (M5): the summary may run first, extraction and its
    /// check after.
    public static let device = TurnLimits(
        modelCalls: 8,
        hiddenCalls: 2,
        hiddenCallsBeforeAnswer: 1,
        outputTokensPerCall: 768,
        outputTokens: 1536,
        wallClock: .seconds(90)
    )

    public let modelCalls: Int?
    /// Of those, the hidden ones (summary, extraction, validation). `0`
    /// skips them all, as a hot or Low Power phone does (D2).
    public let hiddenCalls: Int?
    /// Of the hidden ones, those that may run before the turn has its
    /// answer, while the user waits (M5). `nil` leaves them to
    /// `hiddenCalls`.
    public let hiddenCallsBeforeAnswer: Int?
    /// Kinds of hidden call that wait for a later turn instead of
    /// running on this one, such as `"extract"` on a hot phone (D2).
    public let deferredHiddenCalls: Set<String>
    public let outputTokensPerCall: Int?
    public let outputTokens: Int?
    public let wallClock: Duration?
    public let repeatedFailures: Int?
    /// Requests a turn may send again, smaller, after the model could
    /// not take one (D3: the window was exceeded, or it returned
    /// nothing). `0` throws as before.
    public let overflowRetries: Int
    public let wrapUpTokens: Int
    public let fallbackAnswer: String
}

// MARK: - TurnLimitReason

/// Which limit made a turn wrap up.
public enum TurnLimitReason: Sendable, Equatable, Codable {
    /// `AgentConfig.maxSteps`.
    case steps(Int)
    /// `TurnLimits.modelCalls`, hidden calls included.
    case modelCalls(Int)
    /// `TurnLimits.outputTokens`.
    case outputTokens(Int)
    /// `TurnLimits.wallClock`, in whole seconds.
    case wallClock(seconds: Int)
    /// The same tool failed this many times in a row.
    case repeatedFailures(toolName: String, count: Int)
}

// MARK: - TurnBudget

/// One turn's spending against its `TurnLimits`.
///
/// The agent binds one to `TurnBudget.current` for the length of a
/// turn, so anything that makes a model call on the turn's behalf can
/// ask before it does. Middleware that summarizes or extracts facts
/// calls `admitHidden(_:)`; an app's own hidden calls can do the same.
public final class TurnBudget: @unchecked Sendable {
    // MARK: Lifecycle

    public init(
        limits: TurnLimits,
        maxSteps: Int,
        conditions: DeviceConditions? = nil,
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.limits = limits
        self.conditions = conditions
        self.maxSteps = maxSteps
        self.clock = clock
        self.started = clock()
    }

    // MARK: Public

    /// The budget of the turn running on this task, if any.
    @TaskLocal public static var current: TurnBudget?

    public let limits: TurnLimits

    /// The device's conditions when the turn started (D2), when the
    /// agent reads them.
    public let conditions: DeviceConditions?

    /// Model calls so far, hidden ones included.
    public var modelCalls: Int {
        self.locked { self.answerCalls + self.hiddenTotal }
    }

    /// Hidden calls so far, by kind (`"summarize"`, `"extract"`, ...).
    public var hiddenCalls: [String: Int] {
        self.locked { self.hidden }
    }

    /// Output tokens the turn's own calls produced.
    public var outputTokens: Int {
        self.locked { self.spentTokens }
    }

    /// Why the turn wrapped up, once it has.
    public var reason: TurnLimitReason? {
        self.locked { self.wrapUp }
    }

    /// Hidden calls refused so far, by kind.
    public var refusedHiddenCalls: [String: Int] {
        self.locked { self.refused }
    }

    /// May a hidden model call run now? Counts it when it may.
    ///
    /// A call set aside with `reserveHidden(_:)` always may. Otherwise,
    /// before the turn has answered, the last model call and the
    /// reserved ones are kept, so a hidden call that would take one of
    /// them is refused. The caller skips the call: middleware falls
    /// back the way it does when its model call fails.
    public func admitHidden(_ kind: String) -> Bool {
        self.locked {
            if self.limits.deferredHiddenCalls.contains(kind) {
                self.refused[kind, default: 0] += 1
                return false
            }
            // Reserved calls keep their place under the hidden cap too.
            let holds = (self.reserved[kind] ?? 0) > 0
            // Before the answer the user is waiting (M5).
            if !self.answered, !holds, let cap = self.limits.hiddenCallsBeforeAnswer, self.hiddenBeforeAnswer >= cap {
                self.refused[kind, default: 0] += 1
                return false
            }
            if let cap = self.limits.hiddenCalls, self.hiddenTotal + (holds ? 0 : self.reservedTotal) >= cap {
                self.refused[kind, default: 0] += 1
                return false
            }
            if let held = self.reserved[kind], held > 0 {
                self.reserved[kind] = held - 1
                self.hidden[kind, default: 0] += 1
                self.hiddenBeforeAnswer += self.answered ? 0 : 1
                return true
            }
            let ownRoom = (self.stepRoom[kind] ?? 0) > 0 ? 1 : 0
            if let cap = self.limits.modelCalls {
                let kept = (self.answered ? 0 : 1) + self.reservedTotal + self.stepRoomTotal - ownRoom
                guard self.answerCalls + self.hiddenTotal + kept < cap else {
                    self.refused[kind, default: 0] += 1
                    return false
                }
            }
            if ownRoom > 0 {
                self.stepRoom[kind, default: 1] -= 1
            }
            self.hidden[kind, default: 0] += 1
            self.hiddenBeforeAnswer += self.answered ? 0 : 1
            return true
        }
    }

    /// Set a hidden call aside for after the answer, such as fact
    /// extraction, so the turn's own calls leave room for it: the
    /// wrap-up comes that much sooner instead of the call being
    /// refused.
    public func reserveHidden(_ kind: String) {
        self.locked {
            // Nothing to keep room for when the call waits or hidden
            // calls are off.
            if self.limits.deferredHiddenCalls.contains(kind) {
                return
            }
            // Room the before-answer allowance still holds (the summary,
            // M5) is not reserved away from it.
            let waiting = self.answered
                ? 0
                : max(0, (self.limits.hiddenCallsBeforeAnswer ?? 0) - self.hiddenBeforeAnswer)
            if let cap = self.limits.hiddenCalls, self.hiddenTotal + self.reservedTotal >= cap - waiting {
                // The call may still run, if the summary doesn't: keep it
                // a model call, so the turn's own calls end as soon as
                // they would have, without holding a hidden slot.
                if self.hiddenTotal + self.reservedTotal < cap {
                    self.stepRoom[kind, default: 0] += 1
                }
                return
            }
            self.reserved[kind, default: 0] += 1
        }
    }

    // MARK: Internal

    /// The reason the step about to run must be the wrap-up, or `nil`
    /// when it may offer tools.
    func wrapUpReason(stepIndex: Int) -> TurnLimitReason? {
        self.locked {
            if let reason = self.wrapUp {
                return reason
            }
            let reason = self.limitReached(stepIndex: stepIndex)
            self.wrapUp = reason
            return reason
        }
    }

    /// The generation options for the next call: `base` with its reply
    /// capped by the per-call limit, and by `wrapUpTokens` on the
    /// wrap-up.
    func options(_ base: GenerationOptions, wrappingUp: Bool) -> GenerationOptions {
        var caps = [base.maxTokens, self.limits.outputTokensPerCall].compactMap(\.self)
        if wrappingUp {
            caps.append(self.limits.wrapUpTokens)
        }
        var options = base
        options.maxTokens = caps.min()
        return options
    }

    /// May the turn send a failed request again (D3)? Counts it when
    /// it may.
    func takeOverflowRetry() -> Bool {
        self.locked {
            guard self.retriesTaken < self.limits.overflowRetries else {
                return false
            }
            self.retriesTaken += 1
            return true
        }
    }

    /// One model call of the turn's own ran and produced this text.
    func recordCall(outputTokens: Int) {
        self.locked {
            self.answerCalls += 1
            self.spentTokens += outputTokens
        }
    }

    /// The turn has its answer; hidden calls after it may use the
    /// call that was kept for it.
    func markAnswered() {
        self.locked { self.answered = true }
    }

    /// The limits a delegated child run gets inside this turn (H6):
    /// `base`, tightened to what the turn has left. One model call
    /// stays with the parent for its own answer.
    func childLimits(_ base: TurnLimits) -> TurnLimits {
        self.locked {
            let calls = self.limits.modelCalls.map {
                max(1, $0 - self.answerCalls - self.hiddenTotal - self.reservedTotal - self.stepRoomTotal - 1)
            }
            let tokens = self.limits.outputTokens.map { max(1, $0 - self.spentTokens) }
            let clock = self.limits.wallClock.map { max(.milliseconds(1), $0 - (self.clock() - self.started)) }
            return TurnLimits(
                modelCalls: [base.modelCalls, calls].compactMap(\.self).min(),
                hiddenCalls: 0,
                hiddenCallsBeforeAnswer: 0,
                outputTokensPerCall: [base.outputTokensPerCall, self.limits.outputTokensPerCall].compactMap(\.self)
                    .min(),
                outputTokens: [base.outputTokens, tokens].compactMap(\.self).min(),
                wallClock: [base.wallClock, clock].compactMap(\.self).min(),
                repeatedFailures: base.repeatedFailures,
                overflowRetries: base.overflowRetries,
                wrapUpTokens: base.wrapUpTokens,
                fallbackAnswer: base.fallbackAnswer
            )
        }
    }

    /// A delegated child run spent these model calls and tokens; they
    /// count against this turn (H6).
    func chargeChild(modelCalls: Int, outputTokens: Int) {
        self.locked {
            self.answerCalls += modelCalls
            self.spentTokens += outputTokens
        }
    }

    /// Tool calls a step ran, and whether each failed, in order.
    func recordToolCalls(_ calls: [(name: String, failed: Bool)]) {
        self.locked {
            for call in calls {
                if call.failed, call.name == self.failingTool {
                    self.failingStreak += 1
                } else {
                    self.failingTool = call.failed ? call.name : nil
                    self.failingStreak = call.failed ? 1 : 0
                }
            }
        }
    }

    // MARK: Private

    private let maxSteps: Int
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let started: ContinuousClock.Instant
    private let lock = NSLock()
    private var answerCalls = 0
    private var hidden: [String: Int] = [:]
    private var refused: [String: Int] = [:]
    private var reserved: [String: Int] = [:]
    /// Model calls kept for hidden calls that could not reserve a hidden
    /// slot (it is held for the summary, M5) but may still run.
    private var stepRoom: [String: Int] = [:]
    private var spentTokens = 0
    private var answered = false
    private var hiddenBeforeAnswer = 0
    private var failingTool: String?
    private var failingStreak = 0
    private var wrapUp: TurnLimitReason?
    private var retriesTaken = 0

    private var hiddenTotal: Int {
        self.hidden.values.reduce(0, +)
    }

    private var stepRoomTotal: Int {
        self.stepRoom.values.reduce(0, +)
    }

    private var reservedTotal: Int {
        self.reserved.values.reduce(0, +)
    }

    private func limitReached(stepIndex: Int) -> TurnLimitReason? {
        if stepIndex >= self.maxSteps - 1 {
            return .steps(self.maxSteps)
        }
        if let cap = self.limits.modelCalls,
           self.answerCalls + self.hiddenTotal + self.reservedTotal + self.stepRoomTotal >= cap - 1 {
            return .modelCalls(cap)
        }
        if let cap = self.limits.outputTokens, self.spentTokens >= cap {
            return .outputTokens(cap)
        }
        if let wallClock = self.limits.wallClock, self.clock() - self.started >= wallClock {
            return .wallClock(seconds: Int(wallClock.components.seconds))
        }
        if let streak = self.limits.repeatedFailures, let tool = self.failingTool, self.failingStreak >= streak {
            return .repeatedFailures(toolName: tool, count: self.failingStreak)
        }
        return nil
    }

    private func locked<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}
