import Foundation
import Logging

private let historyLogger = Logger(label: "com.aria.agent.history")

// MARK: - HistoryMiddleware

/// Loads stored conversation history into the agent's state at the
/// start of each run, then persists the run's new conversation back to
/// the same store after every step.
///
/// Wiring this middleware into an `AgentConfig` is enough to give an
/// agent durable memory across runs and process restarts. Consumers
/// only need to send the **new** user message via `AgentInput`; the
/// middleware prepends any prior turns it finds in storage.
///
/// **What gets saved.** Exactly the conversation: the run's own input
/// messages, then every message the loop appends (assistant replies,
/// tool calls and tool results), each once and in order. Context that
/// other middleware injects as `.system` messages — recalled memories,
/// history summaries — is never saved, because it is re-derived on
/// every run and is not something anyone said.
///
/// **Why by identity, not by position.** Other middleware reshape
/// `state.messages` in `beforeStep`: the window drops the oldest turns,
/// summarization collapses them into one system message, and recall
/// inserts a block before the latest user message. A saved-count
/// baseline is meaningless once the list has been shortened or
/// shifted, so turns were lost and injected blocks were saved as
/// conversation. Instead, this middleware remembers which messages are
/// already stored (the loaded history plus what it has saved this run)
/// and, after each step, walks back from the end of the list saving
/// every non-system message it has not seen, stopping at the first one
/// it has. The loop only ever appends at the end, and the other
/// middleware only remove or insert system messages, so the run's new
/// conversation is always the unseen tail.
public final class HistoryMiddleware: AgentMiddleware, @unchecked Sendable {
    // MARK: Lifecycle

    public init(history: any ChatHistory) {
        self.history = history
    }

    // MARK: Public

    public func beforeRun(_ state: AgentState) async throws -> AgentState {
        // Load any prior messages for this thread and prepend them in
        // chronological order. They are already stored, so they start
        // the run as known; the run's input is pending until the first
        // step saves it.
        let loaded = try await history.messages(threadId: state.threadId)
        var newState = state
        newState.messages = loaded + state.messages
        self.locked {
            self.runs[state.threadId] = RunLedger(known: loaded, pendingInputs: state.messages)
        }
        let lastPreview = loaded.last.map { Self.preview(of: $0) } ?? "(none)"
        let beforeRunMessage = "[beforeRun] thread=\(state.threadId) loaded=\(loaded.count) " +
            "incoming=\(state.messages.count) total=\(newState.messages.count) " +
            "lastLoaded={\(lastPreview)}"
        historyLogger.info("\(beforeRunMessage)")
        return newState
    }

    public func afterStep(_ state: AgentState) async throws -> AgentState {
        let ledger = self.locked { self.runs[state.threadId] } ?? RunLedger(known: [], pendingInputs: [])
        let unsaved = Self.unsaved(in: state.messages, ledger: ledger)
        guard !unsaved.isEmpty else {
            historyLogger.debug(
                "[afterStep] thread=\(state.threadId) no-op total=\(state.messages.count)"
            )
            return state
        }
        try await self.history.appendAll(unsaved, threadId: state.threadId)
        self.locked {
            var updated = self.runs[state.threadId] ?? ledger
            updated.known.append(contentsOf: unsaved)
            updated.pendingInputs = []
            self.runs[state.threadId] = updated
        }
        let breakdown = unsaved.map { Self.preview(of: $0) }.joined(separator: " | ")
        let afterStepMessage = "[afterStep] thread=\(state.threadId) persisted=\(unsaved.count) " +
            "total=\(state.messages.count) deltas={\(breakdown)}"
        historyLogger.info("\(afterStepMessage)")
        return state
    }

    public func afterRun(_ state: AgentState, finalEvent _: AgentEvent) async throws -> AgentState {
        self.locked { _ = self.runs.removeValue(forKey: state.threadId) }
        return state
    }

    // MARK: Internal

    /// What one run on one thread has accounted for.
    struct RunLedger {
        /// Messages already in storage: the loaded history, then
        /// everything saved during this run.
        var known: [Message]
        /// The run's input, saved by the first step that persists.
        var pendingInputs: [Message]
    }

    /// The messages to save after a step, in conversation order: any
    /// input not saved yet, then the unseen non-system tail of
    /// `messages`.
    ///
    /// Pure, so tests can drive it without an agent.
    static func unsaved(in messages: [Message], ledger: RunLedger) -> [Message] {
        var tail: [Message] = []
        for message in messages.reversed() {
            if Self.contains(ledger.known, message) {
                break
            }
            if message.role == .system || Self.contains(ledger.pendingInputs, message) {
                continue
            }
            tail.append(message)
        }
        // Inputs come from the ledger, not the list: a window or
        // summary can trim the input out of the prompt before the
        // first step saves it, and an input is conversation whatever
        // its role.
        return ledger.pendingInputs + tail.reversed()
    }

    // MARK: Private

    private let history: any ChatHistory
    private let lock = NSLock()
    private var runs: [String: RunLedger] = [:]

    /// Searches from the end: the message being checked is almost
    /// always one saved moments ago, so the hit is near the end.
    private static func contains(_ messages: [Message], _ message: Message) -> Bool {
        messages.last { $0 == message } != nil
    }

    /// Compact role + truncated-text rendering used by the log lines so
    /// you can see WHAT moved through history without dumping multi-KB
    /// JSON blobs into the log buffer.
    private static func preview(of message: Message) -> String {
        let text = message.textContent
        let trimmed = text.count > 80
            ? String(text.prefix(80)) + "…"
            : text
        return "\(message.role.rawValue):\(trimmed)"
    }

    private func locked<T>(_ block: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return block()
    }
}
