import Foundation
import Halyard

// MARK: - ScriptedTool

/// A tool the scripted conversation can call, with a canned result.
///
/// The output is fixed so a run is deterministic, and its size is
/// chosen by the fixture. That is the point for cost hypotheses: a
/// 600-token result tells you how much of the window old tool output
/// occupies three turns later, which a real tool's variable output
/// would blur.
public struct ScriptedTool: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - delay: How long a call takes before it returns (a slow or
    ///     hung server).
    ///   - failure: When set, every call throws an error with this
    ///     message instead of returning `output`.
    ///   - sideEffect: The call changes something outside the chat
    ///     (sends, books, deletes). Each call that gets that far is
    ///     recorded on the turn's `CrashPlan` (G2).
    public init(
        _ definition: ToolDefinition,
        output: JSONValue,
        delay: Duration? = nil,
        failure: String? = nil,
        sideEffect: Bool = false
    ) {
        self.definition = definition
        self.output = output
        self.delay = delay
        self.failure = failure
        self.sideEffect = sideEffect
    }

    // MARK: Public

    public let definition: ToolDefinition
    public let output: JSONValue
    public let delay: Duration?
    public let failure: String?
    public let sideEffect: Bool

    /// Executable form handed to the system under test.
    public var anyTool: AnyTool {
        let output = self.output
        let delay = self.delay
        let failure = self.failure
        let sideEffect = self.sideEffect
        let name = self.definition.name
        return AnyTool(definition: self.definition) { _, _ in
            if let delay {
                try await Task.sleep(for: delay)
            }
            if let failure {
                throw ScriptedToolError(message: failure)
            }
            if sideEffect {
                let plan = CrashPlan.current
                try plan?.tick("tool.\(name).effect")
                plan?.recordEffect(name)
                try plan?.tick("tool.\(name).return")
            }
            return output
        }
    }
}

// MARK: - ScriptedToolError

/// What a scripted tool with a `failure` throws.
public struct ScriptedToolError: Error, CustomStringConvertible, Sendable {
    public let message: String

    public var description: String {
        self.message
    }
}

// MARK: - ScriptedToolCall

/// A tool call the scripted model makes during a turn, one per step.
public struct ScriptedToolCall: Sendable {
    // MARK: Lifecycle

    public init(_ name: String, arguments: JSONValue = .object([:])) {
        self.name = name
        self.arguments = arguments
    }

    // MARK: Public

    public let name: String
    public let arguments: JSONValue
}

// MARK: - TurnExpectation

/// What should be observable after one turn.
///
/// Every check is a case-insensitive substring match, so a fixture can
/// say "vegetarian" without committing to how a validator phrases the
/// stored fact.
public struct TurnExpectation: Sendable {
    // MARK: Lifecycle

    public init(
        factsProposed: [String] = [],
        recalled: [String] = [],
        notRecalled: [String] = [],
        toolsOffered: [String] = []
    ) {
        self.factsProposed = factsProposed
        self.recalled = recalled
        self.notRecalled = notRecalled
        self.toolsOffered = toolsOffered
    }

    // MARK: Public

    /// Each must appear in at least one memory proposal this turn.
    public let factsProposed: [String]
    /// Each must appear in at least one recalled memory this turn.
    public let recalled: [String]
    /// None may appear in any recalled memory this turn.
    public let notRecalled: [String]
    /// Each tool name must be offered on the turn's first model call.
    public let toolsOffered: [String]

    public var isEmpty: Bool {
        self.factsProposed.isEmpty && self.recalled.isEmpty
            && self.notRecalled.isEmpty && self.toolsOffered.isEmpty
    }
}

// MARK: - ConversationTurn

/// One user message, what the scripted model does with it, and what
/// should be true afterwards.
public struct ConversationTurn: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - user: The user's message.
    ///   - calls: Tool calls the model makes, one per step, before it
    ///     replies.
    ///   - reply: The model's final text. Defaults to a short
    ///     acknowledgement that quotes the user, so history checks can
    ///     tell turns apart.
    ///   - expect: Checks to run after the turn.
    ///   - modelFails: The model errors where it would have replied,
    ///     after making `calls`: an on-device model killed for memory,
    ///     a dropped connection. What the user said, and any step that
    ///     finished, should still be saved.
    ///   - runsAway: How many model calls at the start of the turn run
    ///     away before the scripted ones: no text, no tool call, then
    ///     `contextWindowExceeded`, as a FoundationModels session does
    ///     about one tool turn in six (S15b). Sent again, the request
    ///     plays the turn as scripted.
    ///   - runsAwayAfterTools: With the model running its own tools, the
    ///     first model call runs the turn's tools and then overflows
    ///     instead of replying, as FoundationModels does more often than
    ///     the silent kind (S15b). A later call without tools replies.
    ///   - crashAt: Kill the app at this point of the turn (G2).
    ///   - seesEarlierCalls: The model does not repeat a call the
    ///     conversation shows done (`SeesEarlierCallsModel`).
    ///   - conditions: The device's conditions for this turn (D2).
    ///   - failsOnCall: This model call fails once with `failure` (D3).
    ///   - repeatsOnce: The turn's first model call repeats the last
    ///     plain reply in its request, or echoes the question when there
    ///     is none, as the device model does in a loop (S17); asked
    ///     again, it plays the turn as scripted.
    public init(
        _ user: String,
        calls: [ScriptedToolCall] = [],
        reply: String? = nil,
        expect: TurnExpectation = TurnExpectation(),
        modelFails: Bool = false,
        runsAway: Int = 0,
        runsAwayAfterTools: Bool = false,
        crashAt: Int? = nil,
        seesEarlierCalls: Bool = false,
        toolChanges: [ScriptedTool] = [],
        conditions: DeviceConditions? = nil,
        failsOnCall: Int? = nil,
        failure: ScriptedModelFailure = .overflow,
        expectsTier: ModelTier? = nil,
        repeatsOnce: Bool = false
    ) {
        self.repeatsOnce = repeatsOnce
        self.expectsTier = expectsTier
        self.failsOnCall = failsOnCall
        self.failure = failure
        self.conditions = conditions
        self.toolChanges = toolChanges
        self.crashAt = crashAt
        self.seesEarlierCalls = seesEarlierCalls
        self.user = user
        self.calls = calls
        self.reply = reply ?? "Noted: \(user)"
        self.expect = expect
        self.modelFails = modelFails
        self.runsAway = max(0, runsAway)
        self.runsAwayAfterTools = runsAwayAfterTools
    }

    // MARK: Public

    public let user: String
    public let calls: [ScriptedToolCall]
    public let reply: String
    public let expect: TurnExpectation
    public let modelFails: Bool
    public let runsAway: Int
    public let runsAwayAfterTools: Bool
    /// The point of this turn where the app is killed (`CrashPlan`),
    /// counted from 1; the next turn is the relaunch.
    public let crashAt: Int?
    /// The scripted model skips calls the conversation already shows
    /// done, as a real model reading its context would (G2).
    public let seesEarlierCalls: Bool
    /// From this turn on, these replace the script's tools of the same
    /// name, as when an MCP server rewrites a tool mid-chat (G6).
    public let toolChanges: [ScriptedTool]
    /// The phone's conditions when this turn starts (D2): read by a
    /// stack that adapts to them, ignored by one that does not.
    public let conditions: DeviceConditions?
    /// This model call of the turn (counted from 1) fails once with
    /// `failure`; sent again, it plays as scripted (D3). With the model
    /// running its own tools, the call runs them first.
    public let failsOnCall: Int?
    public let failure: ScriptedModelFailure
    /// Where a routing stack should run this turn (A3); `nil` when any
    /// tier will do.
    public let expectsTier: ModelTier?
    /// The first model call repeats instead of answering (S17).
    public let repeatsOnce: Bool
}

// MARK: - ScriptedModelFailure

/// How a scripted model call fails (D3).
public enum ScriptedModelFailure: Sendable {
    /// "Provided 4,100 tokens, but the maximum allowed is 4,096."
    case overflow
    /// FoundationModels' "the model produced an empty response".
    case emptyResponse
    /// Private Cloud Compute out of quota until a reset an hour out (A2).
    case quotaReached
    /// Rate limited by the server model's load (A2).
    case rateLimited
    /// The network failed under the request (A2).
    case networkFailure
    /// The server model's service is down (A2).
    case serviceUnavailable
    /// The overflow after part of the reply was shown (D3b), as when
    /// FoundationModels ran out of window mid-answer.
    case overflowAfterText

    // MARK: Public

    /// Whether part of the reply streams before the failure.
    public var showsText: Bool {
        self == .overflowAfterText
    }

    /// Whether the model couldn't serve the request at all, so another
    /// model could answer it (A2).
    public var isOutage: Bool {
        switch self {
        case .quotaReached, .rateLimited, .networkFailure, .serviceUnavailable:
            true
        case .overflow, .emptyResponse, .overflowAfterText:
            false
        }
    }

    public var error: AgentError {
        switch self {
        case .overflow, .overflowAfterText:
            .providerRejected(ProviderFailure(
                kind: .contextWindowExceeded,
                message: "Provided 4,100 tokens, but the maximum allowed is 4,096."
            ))
        case .emptyResponse:
            .providerRejected(ProviderFailure(
                kind: .unsupportedTranscript,
                message: "The model produced an empty response."
            ))
        case .quotaReached:
            .providerRejected(ProviderFailure(
                kind: .quotaExceeded,
                message: "Private Cloud Compute quota limit reached.",
                retryAfter: Date(timeIntervalSinceNow: 3600)
            ))
        case .rateLimited:
            .providerRejected(ProviderFailure(kind: .rateLimited, message: "Rate limited."))
        case .networkFailure:
            .providerRejected(ProviderFailure(kind: .networkUnavailable, message: "The network connection was lost."))
        case .serviceUnavailable:
            .providerRejected(ProviderFailure(kind: .serviceUnavailable, message: "The service is unavailable."))
        }
    }
}

// MARK: - ConversationScript

/// A multi-turn chat with a scripted model.
///
/// The model is scripted so the *harness* is what gets measured: what
/// it saves, recalls, offers and spends around a fixed conversation.
/// Whether a real model would have made the same calls is a separate
/// question, answered by `TaskEval` against a live provider.
public struct ConversationScript: Sendable {
    // MARK: Lifecycle

    public init(
        name: String,
        note: String = "",
        tools: [ScriptedTool] = [],
        seedMemories: [String] = [],
        providerRunsTools: Bool = false,
        toolTimeout: Duration? = nil,
        approvals: [String: ToolApproval] = [:],
        approvalLatency: Duration = .zero,
        approvalTimeout: Duration = .seconds(5),
        secrets: [String] = [],
        reportsUsage: Bool = false,
        serverModelWindow: Int? = nil,
        turns: [ConversationTurn]
    ) {
        self.serverModelWindow = serverModelWindow
        self.secrets = secrets
        self.reportsUsage = reportsUsage
        self.approvals = approvals
        self.approvalLatency = approvalLatency
        self.approvalTimeout = approvalTimeout
        self.name = name
        self.note = note
        self.tools = tools
        self.seedMemories = seedMemories
        self.providerRunsTools = providerRunsTools
        self.toolTimeout = toolTimeout
        self.turns = turns
    }

    // MARK: Public

    public let name: String
    public let note: String
    public let tools: [ScriptedTool]
    /// Memories stored before the first turn, so recall can be
    /// exercised without depending on extraction (F1) working.
    public let seedMemories: [String]
    /// The model runs its own tools, as FoundationModels does: one
    /// model call per turn reports each call already executed, then the
    /// reply. Halyard then saves the turn as the user message, one
    /// assistant message carrying the reply *and* the calls, and the
    /// results after it, which is the history shape the device sees.
    public let providerRunsTools: Bool
    /// The per-call tool timeout the system under test should use, when
    /// the script needs one shorter than the default (a slow tool).
    public let toolTimeout: Duration?
    /// How the scripted user answers a `ToolGate` ask, by tool name
    /// (G3). A tool not listed is allowed once; `.noAnswer` means the
    /// user never taps the card (G4).
    public let approvals: [String: ToolApproval]
    /// How long the scripted user takes to answer a card (G4).
    public let approvalLatency: Duration
    /// How long the system's approval center waits for an answer (G4).
    public let approvalTimeout: Duration
    /// Strings that must never reach a request (G7); the runner counts
    /// each request that holds one.
    public let secrets: [String]
    /// The model reports each request's input tokens as
    /// `ReferenceTokenizer` counts them, as FoundationModels can (A1).
    /// The runner records that count on every step as `modelTokens`.
    public let reportsUsage: Bool
    /// The window of a server model (Private Cloud Compute) the app has
    /// besides the on-device model, so a routing stack can send turns
    /// to it (A3); `nil` when there is none.
    public let serverModelWindow: Int?
    public let turns: [ConversationTurn]

    /// The same script with the model running its own tools.
    public func withProviderRunningTools(name: String) -> ConversationScript {
        ConversationScript(
            name: name,
            note: self.note + " The model runs its own tools.",
            tools: self.tools,
            seedMemories: self.seedMemories,
            providerRunsTools: true,
            toolTimeout: self.toolTimeout,
            approvals: self.approvals,
            approvalLatency: self.approvalLatency,
            approvalTimeout: self.approvalTimeout,
            secrets: self.secrets,
            reportsUsage: self.reportsUsage,
            serverModelWindow: self.serverModelWindow,
            turns: self.turns
        )
    }
}
