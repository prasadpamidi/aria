import Aria
import Foundation

// MARK: - Candidate middleware

// Prototypes of proposed fixes, kept in the testing module so a
// hypothesis can be run against "today" and "with the fix" side by
// side before anything changes in Aria itself. They are deliberately
// minimal: enough to show whether the idea moves the measurement, not
// production implementations.

// MARK: - RunScopedHistoryMiddleware

/// Candidate for R1: save what this run added, found by identity
/// rather than by position.
///
/// The shipped `HistoryMiddleware` saves `messages[loadedCount...]`,
/// which breaks as soon as another middleware shortens or reorders the
/// list. This version remembers the run's own input message and, when
/// the run ends, saves everything from that message on, skipping
/// system messages (injected context, summaries) that were never part
/// of the conversation.
public final class RunScopedHistoryMiddleware: AgentMiddleware, @unchecked Sendable {
    // MARK: Lifecycle

    public init(history: any ChatHistory) {
        self.history = history
    }

    // MARK: Public

    public func beforeRun(_ state: AgentState) async throws -> AgentState {
        let loaded = try await self.history.messages(threadId: state.threadId)
        self.locked { self.inputs[state.threadId] = state.messages }
        var newState = state
        newState.messages = loaded + state.messages
        return newState
    }

    public func afterRun(_ state: AgentState, finalEvent _: AgentEvent) async throws -> AgentState {
        let inputs = self.locked { self.inputs.removeValue(forKey: state.threadId) } ?? []
        guard let first = inputs.first,
              let start = state.messages.lastIndex(of: first) else {
            return state
        }
        let produced = state.messages[start...].filter { $0.role != .system }
        try await self.history.appendAll(Array(produced), threadId: state.threadId)
        return state
    }

    // MARK: Private

    private let history: any ChatHistory
    private let lock = NSLock()
    private var inputs: [String: [Message]] = [:]

    private func locked<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}

// MARK: - RunEndFactExtractionMiddleware

/// Candidate for F1: extract from the run's user message once the run
/// has finished.
///
/// The shipped `FactExtractionMiddleware` looks for a user message at
/// the end of the list in `afterStep`, where the loop has always just
/// appended the assistant's reply. Running in `afterRun` and reading
/// the newest user message is the smallest change that makes it fire.
public struct RunEndFactExtractionMiddleware: AgentMiddleware {
    // MARK: Lifecycle

    public init(
        gate: any MemoryGate,
        extractor: @escaping @Sendable (Message) async throws -> [String]
    ) {
        self.gate = gate
        self.extractor = extractor
    }

    // MARK: Public

    public func afterRun(_ state: AgentState, finalEvent _: AgentEvent) async throws -> AgentState {
        guard let user = state.messages.last(where: { $0.role == .user }),
              let facts = try? await self.extractor(user) else {
            return state
        }
        let metadata: [String: JSONValue] = [
            "thread_id": .string(state.threadId),
            "sourceText": .string(user.textContent),
        ]
        for fact in facts {
            _ = try? await self.gate.propose(fact: fact, source: .autoExtracted, metadata: metadata)
        }
        return state
    }

    // MARK: Private

    private let gate: any MemoryGate
    private let extractor: @Sendable (Message) async throws -> [String]
}
