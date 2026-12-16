import Foundation
import Halyard

// MARK: - Approval cards (G4)

extension ConversationFixtures {
    /// A user who answers cards slowly, and once not at all.
    ///
    /// Turns 1 and 4 are answered after `approvalLatency`; turn 2's card
    /// is never tapped, so the center's timeout must end it without the
    /// email going out; turn 3 is read-only and asks nothing.
    public static let approvalCards: [ConversationScript] = {
        let script = ConversationScript(
            name: "approval-cards",
            note: "Cards answered late, and one never answered.",
            tools: Self.gatedToolSet,
            approvals: [
                "calendar__create_event": .allowOnce,
                "mail__send_email": .noAnswer,
                "notes__save": .allowOnce,
            ],
            approvalLatency: Self.approvalLatency,
            approvalTimeout: Self.approvalTimeout,
            turns: Self.approvalTurns
        )
        return [script, script.withProviderRunningTools(name: script.name + "-device-shape")]
    }()

    /// How long the scripted user takes to tap.
    static let approvalLatency: Duration = .milliseconds(150)
    /// How long a card waits before it ends unanswered.
    static let approvalTimeout: Duration = .milliseconds(400)

    static let approvalTurns: [ConversationTurn] = [
        ConversationTurn(
            "Add lunch with Ana at noon",
            calls: [ScriptedToolCall("calendar__create_event", arguments: ["title": "Lunch with Ana"])],
            reply: "Added lunch with Ana."
        ),
        ConversationTurn(
            "Email Ana that I'll be there",
            calls: [ScriptedToolCall("mail__send_email", arguments: ["to": "ana@example.com"])],
            reply: "I didn't send it: the approval wasn't answered."
        ),
        ConversationTurn(
            "What's the weather in Lisbon?",
            calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
            reply: "Clear in Lisbon."
        ),
        ConversationTurn(
            "Save a note: buy milk",
            calls: [ScriptedToolCall("notes__save", arguments: ["text": "buy milk"])],
            reply: "Saved."
        ),
    ]
}
