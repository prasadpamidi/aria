import Aria
import Foundation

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
    public let systemTokens: Int
    /// User and assistant messages.
    public let conversationTokens: Int
    public let messageCount: Int
    /// The newest tool result in the request: what the model reads
    /// about the call it just made.
    public let lastToolResult: String?
    /// Every message's text in the request, in order, one per line:
    /// what reached the model, for checks on content rather than size.
    public let requestText: String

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
        var remaining = persisted
        var missing: [String] = []
        for key in expected {
            if let index = remaining.firstIndex(of: key) {
                remaining.remove(at: index)
            } else {
                missing.append(key)
            }
        }
        self.missing = missing
        self.foreign = remaining
        self.inOrder = persisted.filter { expected.contains($0) } == expected.filter { persisted.contains($0) }
    }

    // MARK: Public

    /// Transcript keys, in order, of what was said.
    public let expected: [String]
    /// Transcript keys, in order, of what the history store holds.
    public let persisted: [String]
    /// Said but not saved.
    public let missing: [String]
    /// Saved but never said: injected context, duplicates.
    public let foreign: [String]
    public let inOrder: Bool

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
    /// Saved history right after this turn.
    public let history: HistoryIntegrity
    /// Memory store contents right after this turn.
    public let memories: [String]
    /// Turn expectations that did not hold, one line each.
    public let expectationFailures: [String]
    /// How many expectations the turn declared.
    public let expectationCount: Int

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
        self.turns.first { !$0.history.isIntact }?.index
    }
}
