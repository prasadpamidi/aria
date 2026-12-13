import Aria
import Foundation

// Prototypes of proposed fixes, kept in the testing module so a
// hypothesis can be run against "today" and "with the fix" side by
// side before anything changes in Aria itself. They are deliberately
// minimal: enough to show whether the idea moves the measurement, not
// production implementations.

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
