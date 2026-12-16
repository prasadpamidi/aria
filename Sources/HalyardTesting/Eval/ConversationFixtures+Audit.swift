import Foundation
import Halyard

// MARK: - Audited chat (G5)

extension ConversationFixtures {
    /// A 30-turn tool chat whose calls end every way a call can: run,
    /// allowed by the user, refused, failed and timed out.
    public static let auditedChat: [ConversationScript] = {
        let script = ConversationScript(
            name: "audited-chat-30",
            note: "Thirty turns of tool calls that succeed, are refused, fail and time out.",
            tools: Self.gatedToolSet + Self.auditExtraTools,
            toolTimeout: .milliseconds(100),
            approvals: ["files__delete": .deny(reason: "the user said no")],
            turns: (0..<30).map { Self.auditTurns[$0 % Self.auditTurns.count] }
        )
        return [script, script.withProviderRunningTools(name: script.name + "-device-shape")]
    }()

    /// How each audited call should end, by tool name.
    static let auditOutcomes: [String: ToolCallOutcome] = [
        "simplemcp__get_weather": .succeeded,
        "calendar__create_event": .succeeded,
        "mail__send_email": .succeeded,
        "files__delete": .denied,
        "web__fetch": .failed,
        "reports__export": .timedOut,
    ]

    static let auditTurns: [ConversationTurn] = [
        ConversationTurn(
            "What's the weather in Lisbon?",
            calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
            reply: "Clear in Lisbon."
        ),
        ConversationTurn(
            "Add lunch with Ana and email her",
            calls: [
                ScriptedToolCall("calendar__create_event", arguments: ["title": "Lunch with Ana"]),
                ScriptedToolCall("mail__send_email", arguments: ["to": "ana@example.com"]),
            ],
            reply: "Added and emailed."
        ),
        ConversationTurn(
            "Delete my old drafts folder",
            calls: [ScriptedToolCall("files__delete", arguments: ["path": "drafts/old"])],
            reply: "I didn't delete it: you said no."
        ),
        ConversationTurn(
            "Fetch the Q2 page",
            calls: [ScriptedToolCall("web__fetch", arguments: ["url": "https://example.com/q2"])],
            reply: "I couldn't fetch it."
        ),
        ConversationTurn(
            "Export the sales report",
            calls: [ScriptedToolCall("reports__export", arguments: ["name": "sales"])],
            reply: "The export timed out."
        ),
    ]

    static let auditExtraTools: [ScriptedTool] = [
        ScriptedTool(
            ToolDefinition(
                name: "web__fetch",
                description: "Fetch a web page.",
                inputSchema: .object(properties: [:], required: []),
                effect: .readOnly
            ),
            output: ["text": ""],
            failure: "offline"
        ),
        ScriptedTool(
            ToolDefinition(
                name: "reports__export",
                description: "Export a report.",
                inputSchema: .object(properties: [:], required: []),
                effect: .readOnly
            ),
            output: ["ok": true],
            delay: .milliseconds(400)
        ),
    ]
}
