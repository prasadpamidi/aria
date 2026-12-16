import Foundation
import Halyard

// Prototypes of proposed fixes, kept in the testing module so a
// hypothesis can be run against "today" and "with the fix" side by
// side before anything changes in Halyard or Avyra. They are deliberately
// minimal: enough to show whether the idea moves the measurement, not
// production implementations. A candidate is deleted once its fix
// lands (R1's run-scoped history and F1's run-end extraction went
// that way).

// MARK: - CandidateExtractionMetadata

/// Candidate for F1c: the metadata closure Avyra passes to
/// `FactExtractionMiddleware`, reading the user's words from the
/// message facts were extracted from instead of from the final state.
///
/// Avyra's closure today searches `state.messages` for the last user
/// message. Extraction now runs at the end of the run, when a window
/// may have trimmed a long tool turn's input out of the list, so the
/// provenance text it attaches is empty or belongs to an earlier turn.
public enum CandidateExtractionMetadata {
    /// Avyra's closure today: the last user message left in the state.
    public static func fromState(_ state: AgentState) -> [String: JSONValue] {
        let userText = state.messages.last { $0.role == .user }?.textContent ?? ""
        return ["thread_id": .string(state.threadId), "sourceText": .string(userText)]
    }

    /// The fix: the message extraction read.
    public static func fromSource(_ state: AgentState, _ source: Message) -> [String: JSONValue] {
        ["thread_id": .string(state.threadId), "sourceText": .string(source.textContent)]
    }
}
