import Foundation
import Halyard

// MARK: - StepMeasurement

/// What one model call was sent, measured from the request itself.
///
/// Read off the provider's recorded invocation rather than the
/// assembler's allocation, so it holds for any stack — with or without
/// an assembler — and counts what actually reached the model.
public struct StepMeasurement: Sendable {
    public let toolNames: [String]
    public let toolDefinitionTokens: Int
    /// Tool-result messages in the request, from this turn and earlier.
    public let toolResultTokens: Int
    /// Text tokens of the biggest single tool result in the request,
    /// without the message envelope: what a per-result limit bounds.
    public let largestToolResultTokens: Int
    public let systemTokens: Int
    /// User and assistant messages.
    public let conversationTokens: Int
    public let messageCount: Int
    /// Text of the newest user message in the request, if any: whether
    /// the model can still see what it was asked.
    public let latestUserText: String?
    /// Role of the first non-system message: a chat template expects a
    /// user message there, and a reply or tool result with nothing
    /// before it is a transcript some providers refuse.
    public let firstConversationRole: Message.Role?
    /// Tool results in the request whose call is not in it.
    public let orphanedToolResults: Int
    /// Call ids of the tool results in the request, in order, leaving
    /// out results replaced by a "left out to fit the window" note.
    public let toolResultCallIds: [String]
    /// Tool result tokens in the request, summed by the turn whose call
    /// produced them (from the scripted call ids, `t<turn>c<call>`).
    public let toolResultTokensByTurn: [Int: Int]
    /// The newest tool result in the request: what the model reads
    /// about the call it just made.
    public let lastToolResult: String?
    /// Every message's text in the request, in order, one per line:
    /// what reached the model, for checks on content rather than size.
    public let requestText: String
    /// The reply cap the call was sent with (`maxTokens`), if any (D2).
    public var replyCap: Int?
    /// The request's input tokens as the model counts them, in scripts
    /// whose model reports usage (A1).
    public var modelTokens: Int?

    public var totalTokens: Int {
        self.toolDefinitionTokens + self.toolResultTokens + self.systemTokens + self.conversationTokens
    }

    /// Everything tools cost on this call: their definitions plus the
    /// results they left in history.
    public var toolTokens: Int {
        self.toolDefinitionTokens + self.toolResultTokens
    }
}

// MARK: - HistoryIntegrity

/// Saved history compared with what the conversation actually said.
public struct HistoryIntegrity: Sendable {
    // MARK: Lifecycle

    public init(expected: [String], persisted: [String]) {
        self.expected = expected
        self.persisted = persisted
        self.wasChecked = true
        // Counted multisets, so a 3,000-message history compares in
        // linear time. Same result as matching each expected key to
        // its first unmatched saved copy: what is left over, in saved
        // order, is foreign.
        var saved: [String: Int] = [:]
        for key in persisted {
            saved[key, default: 0] += 1
        }
        var said: [String: Int] = [:]
        var missing: [String] = []
        for key in expected {
            said[key, default: 0] += 1
            if said[key, default: 0] > saved[key, default: 0] {
                missing.append(key)
            }
        }
        var matched: [String: Int] = [:]
        var foreign: [String] = []
        for key in persisted {
            matched[key, default: 0] += 1
            if matched[key, default: 0] > said[key, default: 0] {
                foreign.append(key)
            }
        }
        self.missing = missing
        self.foreign = foreign
        let expectedSet = Set(expected)
        let persistedSet = Set(persisted)
        self.inOrder = persisted.filter { expectedSet.contains($0) } == expected.filter { persistedSet.contains($0) }
    }

    private init(unchecked _: Void) {
        self.expected = []
        self.persisted = []
        self.missing = []
        self.foreign = []
        self.inOrder = true
        self.wasChecked = false
    }

    // MARK: Public

    /// Placeholder for a turn whose history was not compared.
    public static let notChecked = HistoryIntegrity(unchecked: ())

    /// Transcript keys, in order, of what was said.
    public let expected: [String]
    /// Transcript keys, in order, of what the history store holds.
    public let persisted: [String]
    /// Said but not saved.
    public let missing: [String]
    /// Saved but never said: injected context, duplicates.
    public let foreign: [String]
    public let inOrder: Bool
    /// `false` for a turn between checkpoints (see
    /// `ConversationRunOptions`); such a value says nothing.
    public let wasChecked: Bool

    public var isIntact: Bool {
        self.missing.isEmpty && self.foreign.isEmpty && self.inOrder
    }

    /// A stable, comparable key for a message: role plus content, with
    /// tool messages keyed by call id since their rendering is the
    /// tool's business.
    public static func key(_ message: Message) -> String {
        switch message.role {
        case .user:
            return "user: \(message.textContent)"
        case .assistant:
            let calls = message.toolCalls.map(\.name).joined(separator: ",")
            return calls.isEmpty
                ? "assistant: \(message.textContent)"
                : "assistant: \(message.textContent) -> \(calls)"
        case .tool:
            return "tool: \(message.toolCallId ?? "?")"
        case .system:
            return "system: \(message.textContent.prefix(48))"
        }
    }
}

// MARK: - TurnTrace

/// Everything observed during one turn.
public struct TurnTrace: Sendable {
    public let index: Int
    public let user: String
    public let answer: String
    /// Set when the turn ended in an error rather than a reply.
    public let error: String?
    public let toolsCalled: [String]
    public let steps: [StepMeasurement]
    public let probe: ProbeSnapshot
    /// Saved history right after this turn, compared with what was
    /// said; `HistoryIntegrity.notChecked` between checkpoints.
    public let history: HistoryIntegrity
    /// Messages in saved history right after this turn.
    public let savedMessageCount: Int
    /// UTF-8 bytes of text in saved history right after this turn.
    public let savedBytes: Int
    /// Wall-clock time of the turn: building the agent and running it,
    /// with a scripted model, so this is the harness's own overhead.
    public let duration: Duration
    /// Memory store contents right after this turn.
    public let memories: [String]
    /// Turn expectations that did not hold, one line each.
    public let expectationFailures: [String]
    /// How many expectations the turn declared.
    public let expectationCount: Int
    /// The crash points the turn reached, in order (`CrashPlan`).
    public var crashPoints: [String] = []
    /// The point the app was killed at, for a turn with `crashAt`.
    public var crashedAt: String?
    /// Side effects that happened in the turn, by tool name.
    public var sideEffects: [String] = []
    /// Saved history right after the turn, kept only for scripts that
    /// kill the app (`crashAt`), whose hypotheses read what was saved.
    public var savedMessages: [Message] = []
    /// Requests this turn that held one of the script's `secrets` (G7).
    public var secretLeaks = 0
    /// Whether saved history held one of the script's secrets after the
    /// turn (G7).
    public var savedSecret = false

    public var auxiliaryCallCount: Int {
        self.probe.auxiliaryCalls.values.reduce(0, +)
    }

    /// Tools offered on the turn's first model call.
    public var toolsOffered: [String] {
        self.steps.first?.toolNames ?? []
    }
}

// MARK: - ConversationTrace

/// One script run end to end against one system.
public struct ConversationTrace: Sendable {
    public let script: ConversationScript
    public let turns: [TurnTrace]

    /// Saved history after the last turn.
    public var finalHistory: HistoryIntegrity {
        self.turns.last?.history ?? HistoryIntegrity(expected: [], persisted: [])
    }

    /// First turn after which saved history stopped matching.
    public var firstHistoryDivergence: Int? {
        self.turns.first { $0.history.wasChecked && !$0.history.isIntact }?.index
    }
}
