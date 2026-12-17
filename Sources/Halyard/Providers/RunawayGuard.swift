import Foundation

// MARK: - RunawayGuard

/// Keeps a model turn that runs away from costing the turn.
///
/// On the 4,096-token on-device model about one tool turn in six to
/// twenty runs away: it generates for 70–90 s and then fails with
/// `contextWindowExceeded`, from a start under 700 tokens, with the
/// reply capped (S15b). On the Mac it came in two shapes:
///
/// - **Silent:** no text and no tool call until the window fills.
///   Sent again, the same request answered in a few seconds.
/// - **After a tool:** the model calls a tool within about 3 s, gets
///   its result, and then never answers: it stalls, or calls tools
///   again and again (12 results in one turn), until the window fills.
///
/// The guard watches each attempt that offers tools:
///
/// - Until the attempt makes *progress* (visible text, a tool call, or
///   `Progress.mark()` from inside a tool the session runs itself), its
///   events are held back. Silent past `silenceLimit`, or failing with
///   `contextWindowExceeded` first, it is abandoned and the request sent
///   again: `retriesWithTools` more times, then once with no tools.
/// - Once a tool the provider runs itself has been called, nothing is
///   ever sent again (the tool may have had side effects), but the turn
///   can still be finished: if the attempt then goes `silenceLimit`
///   without progress, calls more than `maxToolCalls` tools, or
///   overflows before showing text, it is stopped and the model asked,
///   with no tools offered, to answer from the results it already has
///   (`Attempt.answerFromResults`).
/// - Once text is on screen the attempt stands, errors included.
///
/// Tool calls the caller runs (`toolCallStart`) end the provider's
/// stream on their own, so they commit the attempt outright.
public struct RunawayGuard: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - silenceLimit: How long an attempt may go without progress.
    ///     Long enough for a slow first token on a hot phone; far
    ///     shorter than a runaway, which on device fails at 70–90 s.
    ///   - retriesWithTools: Attempts sent again unchanged after the
    ///     first one runs away silently.
    ///   - fallsBackWithoutTools: After those, send the request once
    ///     more with no tools offered.
    ///   - maxToolCalls: Tool calls one attempt may make before it is
    ///     stopped and answered from its results.
    ///   - answersAfterFailedTools: When every tool the attempt ran has
    ///     failed, stop it before it writes anything and ask, with no
    ///     tools offered, for the failure in one sentence and then the
    ///     rest of the request (`StopReason.toolsFailed`).
    ///   - report: Told how every attempt ended, for diagnostics.
    public init(
        silenceLimit: Duration = .seconds(30),
        retriesWithTools: Int = 1,
        fallsBackWithoutTools: Bool = true,
        maxToolCalls: Int = 8,
        answersAfterFailedTools: Bool = true,
        report: (@Sendable (AttemptReport) -> Void)? = nil
    ) {
        self.silenceLimit = silenceLimit
        self.retriesWithTools = max(0, retriesWithTools)
        self.fallsBackWithoutTools = fallsBackWithoutTools
        self.maxToolCalls = max(1, maxToolCalls)
        self.answersAfterFailedTools = answersAfterFailedTools
        self.report = report
    }

    // MARK: Public

    /// A tool call the provider ran, with its result.
    public struct ExecutedCall: Sendable, Equatable {
        // MARK: Lifecycle

        public init(call: ToolCall, result: ToolExecutionResult) {
            self.call = call
            self.result = result
        }

        // MARK: Public

        public let call: ToolCall
        public let result: ToolExecutionResult
    }

    /// One attempt at the request.
    ///
    /// `compacted` attempts follow one that overflowed at once, before
    /// generating anything: the request itself was over the window, so
    /// sending it unchanged can only fail again. They leave out the
    /// results of earlier turns' tool calls
    /// (`RunawayGuard.messages(_:for:)`).
    public enum Attempt: Sendable, Equatable, CustomStringConvertible {
        /// The request as given; `0` is the first try.
        case withTools(retry: Int, compacted: Bool = false)
        /// The last resort: the same messages, no tools offered.
        case withoutTools(compacted: Bool = false)
        /// No tools offered: answer from what the stopped attempt's
        /// tools returned. Send `RunawayGuard.answerMessages(_:from:)`.
        case answerFromResults([ExecutedCall])

        // MARK: Public

        public var offersTools: Bool {
            if case .withTools = self {
                return true
            }
            return false
        }

        /// Whether earlier turns' tool results are left out.
        public var isCompacted: Bool {
            switch self {
            case let .withTools(_, compacted), let .withoutTools(compacted):
                compacted
            case .answerFromResults:
                false
            }
        }

        public var description: String {
            switch self {
            case let .withTools(retry, compacted):
                "withTools(retry: \(retry)\(compacted ? ", compacted" : ""))"
            case let .withoutTools(compacted):
                compacted ? "withoutTools(compacted)" : "withoutTools"
            case let .answerFromResults(calls):
                "answerFromResults(\(calls.count) results)"
            }
        }
    }

    /// Why an attempt was stopped.
    public enum StopReason: String, Sendable, Equatable {
        /// No text and no tool call within the silence limit.
        case silentBeforeProgress
        /// `contextWindowExceeded` before any text or tool call.
        case overflowBeforeProgress
        /// A tool ran, then nothing for the silence limit.
        case stalledAfterTools
        /// A tool ran, then `contextWindowExceeded` before any text.
        case overflowAfterTools
        /// More tool calls than `maxToolCalls`.
        case tooManyToolCalls
        /// Every tool the attempt ran failed, before any text.
        ///
        /// Asked to plan a five-day London trip, the on-device model
        /// called the weather tool, read a timeout, and answered only
        /// "I couldn't retrieve the weather. Would you like help with
        /// other aspects of your trip?" in 12 of 12 device runs, with
        /// the failure guidance in the tool's result telling it to go
        /// on and help. Asked again without tools, with the failure
        /// spelled out, it has nothing left to wait on.
        case toolsFailed
    }

    /// An attempt stopped, and the one that follows it.
    public struct Retry: Sendable, Equatable {
        public let abandoned: Attempt
        public let next: Attempt
        public let reason: StopReason
    }

    /// How one attempt ended.
    public struct AttemptReport: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable, CustomStringConvertible {
            /// Ran to its end after making progress; `by` names what
            /// showed first (`text`, `toolCallStart`, `toolCallExecuted`,
            /// `mark`).
            case committed(by: String)
            /// Ended normally without ever making progress.
            case finishedSilent
            /// Stopped by the guard.
            case stopped(StopReason)
            /// Failed with an error that is passed on.
            case failed(String)

            // MARK: Public

            public var description: String {
                switch self {
                case let .committed(by):
                    "committed(by: \(by))"
                case .finishedSilent:
                    "finishedSilent"
                case let .stopped(reason):
                    "stopped(\(reason.rawValue))"
                case let .failed(error):
                    "failed(\(error))"
                }
            }
        }

        public let attempt: Attempt
        public let outcome: Outcome
        /// From the attempt's start to its end.
        public let elapsed: Duration
        /// From the attempt's start to its first progress, if any.
        public let firstProgress: Duration?
        /// Tools the provider ran during the attempt.
        public let toolCalls: Int
    }

    /// Lets code that runs inside an attempt (a tool the model's own
    /// session calls) report progress the event stream does not show.
    public final class Progress: @unchecked Sendable {
        // MARK: Lifecycle

        init(maxToolCalls: Int = .max) {
            self.maxToolCalls = maxToolCalls
        }

        // MARK: Public

        /// A tool is being called; call `markFinished()` when it
        /// returns. `false` once the attempt has made
        /// more than its share of calls: the tool should not run, and
        /// should tell the model to answer with what it has
        /// (`RunawayGuard.toolCallLimitMessage`).
        @discardableResult
        public func mark() -> Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            self.calls += 1
            self.lastMark = ContinuousClock.now
            guard self.calls <= self.maxToolCalls else {
                return false
            }
            self.inFlight += 1
            return true
        }

        /// A tool that `mark()` let run has returned. The silence limit
        /// counts from here, not from the call: a slow tool is not the
        /// model stalling.
        public func markFinished() {
            self.lock.lock()
            self.inFlight = max(0, self.inFlight - 1)
            self.lastMark = ContinuousClock.now
            let hook = self.finishedHook
            self.lock.unlock()
            hook?()
        }

        /// How a tool that `mark()` let run went, before its
        /// `markFinished()`: failed when the tool itself threw or timed
        /// out. Calls refused before they ran (missing arguments, a
        /// denial) are not noted: what the model reads then asks it to
        /// do something else.
        public func noteResult(_ call: ToolCall, result: ToolExecutionResult) {
            self.lock.lock()
            defer { self.lock.unlock() }
            if result.isError {
                self.failedCalls.append(ExecutedCall(call: call, result: result))
            } else {
                self.succeeded = true
            }
        }

        // MARK: Internal

        /// Told, outside the lock, each time a call returns.
        var onFinished: (@Sendable () -> Void)? {
            get {
                self.lock.lock()
                defer { self.lock.unlock() }
                return self.finishedHook
            }
            set {
                self.lock.lock()
                defer { self.lock.unlock() }
                self.finishedHook = newValue
            }
        }

        /// Calls that ran and failed, and whether any that ran worked.
        var outcomes: (failed: [ExecutedCall], anySucceeded: Bool) {
            self.lock.lock()
            defer { self.lock.unlock() }
            return (self.failedCalls, self.succeeded)
        }

        var isMarked: Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.calls > 0
        }

        var isExhausted: Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.calls > self.maxToolCalls
        }

        var callCount: Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.calls
        }

        /// Tools running now.
        var running: Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.inFlight
        }

        var lastMarkAt: ContinuousClock.Instant? {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.lastMark
        }

        // MARK: Private

        private let lock = NSLock()
        private let maxToolCalls: Int
        private var calls = 0
        private var inFlight = 0
        private var lastMark: ContinuousClock.Instant?
        private var failedCalls: [ExecutedCall] = []
        private var succeeded = false
        private var finishedHook: (@Sendable () -> Void)?
    }

    /// What a tool tells the model when the attempt is out of calls.
    public static let toolCallLimitMessage =
        "Tool call limit reached for this turn. Don't call any more tools: answer with the results you have."

    /// No guard: every attempt passes straight through.
    public static let off = RunawayGuard(
        retriesWithTools: 0,
        fallsBackWithoutTools: false,
        answersAfterFailedTools: false
    )

    /// What an earlier tool result says once it is left out.
    public static let omittedResult = "(Earlier tool result left out to fit the window.)"

    public let silenceLimit: Duration
    public let retriesWithTools: Int
    public let fallsBackWithoutTools: Bool
    public let maxToolCalls: Int
    public let answersAfterFailedTools: Bool
    public let report: (@Sendable (AttemptReport) -> Void)?

    /// The attempts made when each one runs away silently, in order.
    public var attempts: [Attempt] {
        let withTools = (0...self.retriesWithTools).map { Attempt.withTools(retry: $0) }
        return withTools + (self.fallsBackWithoutTools ? [.withoutTools()] : [])
    }

    /// The messages to send for `attempt`: `messages` unchanged, with
    /// earlier turns' tool results left out when it is compacted, or
    /// with the results to answer from (`answerMessages(_:from:)`).
    public static func messages(_ messages: [Message], for attempt: Attempt) -> [Message] {
        if case let .answerFromResults(calls) = attempt {
            return self.answerMessages(messages, from: calls)
        }
        return attempt.isCompacted ? Self.leavingOutEarlierResults(messages) : messages
    }

    /// `messages` with every tool result before the last user message
    /// replaced by `omittedResult`, keeping the calls, so the request
    /// shrinks without breaking call and result pairs.
    ///
    /// On the Mac a turn that gathered seven digests was saved whole, and
    /// every later request opened over the window (4,098–4,508 tokens)
    /// and failed at once, with tools or without.
    public static func leavingOutEarlierResults(_ messages: [Message]) -> [Message] {
        guard let lastUser = messages.lastIndex(where: { $0.role == .user }) else {
            return messages
        }
        return messages.enumerated().map { index, message in
            guard index < lastUser, message.role == .tool, let callId = message.toolCallId else {
                return message
            }
            return .tool(callId: callId, text: Self.omittedResult, metadata: message.metadata)
        }
    }

    /// `messages` for an `answerFromResults` attempt: the conversation,
    /// then a request to answer the last user message from `calls`.
    ///
    /// The results go in as text, not as tool call and result entries,
    /// so the request is valid with no tools offered. They are cut to
    /// fit `maxCharacters` together: a looping turn can gather eight
    /// pages of a large result, and handed back whole they overflowed
    /// the window again (25,397 tokens on the Mac). A call repeated with
    /// the same arguments is listed once, with its latest result.
    public static func answerMessages(
        _ messages: [Message],
        from calls: [ExecutedCall],
        maxCharacters: Int = 2400
    ) -> [Message] {
        var seen = Set<String>()
        var distinct: [ExecutedCall] = []
        for executed in calls.reversed() {
            let key = executed.call.name + "\u{1F}" + Self.text(of: executed.call.arguments)
            if seen.insert(key).inserted {
                distinct.insert(executed, at: 0)
            }
        }
        let share = max(200, maxCharacters / max(1, distinct.count))
        let results = distinct.isEmpty
            ? "None of them returned a result."
            : distinct.map { executed in
                let text = Self.text(of: executed.result.output)
                let cut = text.count > share ? String(text.prefix(share)) + " … (cut)" : text
                return "\(executed.call.name): \(cut)"
            }
            .joined(separator: "\n\n")
        if !distinct.isEmpty, distinct.allSatisfy(\.result.isError) {
            return messages + [.user(Self.failedToolsNote(results))]
        }
        let note = "You already called tools for my last message. Their results:\n\n\(results)\n\n"
            + "Answer my last message from these results now, without calling any tool."
        return messages + [.user(note)]
    }

    /// Whether `error` is the window filling up, by kind or, when a
    /// provider could not classify it, by its message. FoundationModels
    /// words it two ways ("Content contains 4,098 tokens, which exceeds
    /// the maximum allowed context size", "Provided 4,411 tokens, but
    /// the maximum allowed is 4,096").
    public static func isContextOverflow(_ error: any Error) -> Bool {
        guard case let .providerRejected(failure) = error as? AgentError else {
            return false
        }
        if failure.kind == .contextWindowExceeded {
            return true
        }
        let message = failure.message.lowercased()
        return message.contains("tokens") && message.contains("maximum allowed")
    }

    // MARK: Internal

    /// The request after every tool call failed: `results` are the
    /// failures as `answerMessages(_:from:)` lists them.
    ///
    /// It asks for the failure first, in one sentence, and then the
    /// rest of the request. Told only that a tool failed, the on-device
    /// model reported it and offered help instead of giving it. Told to
    /// "do the rest" without the line on what the call would have
    /// returned, it answered "What's the weather in Dublin?" with the
    /// failure and then "cloudy with a chance of light rain" (S17, 1 of
    /// 12 on device).
    static func failedToolsNote(_ results: String) -> String {
        "What you called for my last message failed:\n\n\(results)\n\n"
            + "Answer now, without calling any tool. "
            + "Start with one short sentence saying what you couldn't get and why, "
            + "for example \"I couldn't get the weather: the request timed out.\" "
            + "Never state or guess what the failed call would have returned: "
            + "no weather, prices, figures or account details, not even typical ones. "
            + "If my message asked for more than that, do the rest in full right after, "
            + "without asking whether I want it. "
            + "If that was all I asked for, stop after the first sentence."
    }

    /// A tool's output as the model would read it.
    static func text(of output: JSONValue) -> String {
        if case let .string(text) = output {
            return text
        }
        if case let .object(fields) = output, fields.count == 1, case let .string(text)? = fields["text"] {
            return text
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(output)).flatMap { String(data: $0, encoding: .utf8) } ?? "\(output)"
    }
}
