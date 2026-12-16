import Foundation
import Halyard

// MARK: - Gated tools (G3)

extension ConversationFixtures {
    /// Tools with every kind of effect, and a user who approves some
    /// calls, grants one tool for the conversation, and refuses one.
    ///
    /// Turn 5 calls the tool granted in turn 2 again: with grants held
    /// by the app it should not ask (G3c). Turn 6 repeats the email,
    /// approved only once in turn 3, so it asks again.
    public static let gatedTools: [ConversationScript] = {
        let script = ConversationScript(
            name: "gated-tools",
            note: "Read-only, side-effecting, destructive and unannotated tools under a gate.",
            tools: Self.gatedToolSet,
            approvals: [
                "calendar__create_event": .allowForThread,
                "mail__send_email": .allowOnce,
                "files__delete": .deny(reason: "the user said no"),
            ],
            turns: Self.gatedTurns
        )
        return [script, script.withProviderRunningTools(name: script.name + "-device-shape")]
    }()

    /// Each turn calls one tool.
    static let gatedTurns: [ConversationTurn] = [
        ConversationTurn(
            "What's the weather in Lisbon?",
            calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
            reply: "Clear in Lisbon."
        ),
        ConversationTurn(
            "Add lunch with Ana at noon",
            calls: [ScriptedToolCall("calendar__create_event", arguments: ["title": "Lunch with Ana"])],
            reply: "Added lunch with Ana."
        ),
        ConversationTurn(
            "Email Ana that I'll be there",
            calls: [ScriptedToolCall("mail__send_email", arguments: ["to": "ana@example.com"])],
            reply: "Emailed Ana."
        ),
        ConversationTurn(
            "Delete my old drafts folder",
            calls: [ScriptedToolCall("files__delete", arguments: ["path": "drafts/old"])],
            reply: "I didn't delete it: you said no."
        ),
        ConversationTurn(
            "Also add coffee with Bo at 4",
            calls: [ScriptedToolCall("calendar__create_event", arguments: ["title": "Coffee with Bo"])],
            reply: "Added coffee with Bo."
        ),
        ConversationTurn(
            "Email Bo the time",
            calls: [ScriptedToolCall("mail__send_email", arguments: ["to": "bo@example.com"])],
            reply: "Emailed Bo."
        ),
        ConversationTurn(
            "Save a note: buy milk",
            calls: [ScriptedToolCall("notes__save", arguments: ["text": "buy milk"])],
            reply: "Saved."
        ),
    ]

    /// One tool per `ToolEffect`, and one that declares none.
    static let gatedToolSet: [ScriptedTool] = [
        ScriptedTool(
            ToolDefinition(
                name: "simplemcp__get_weather",
                description: "Get the current weather for a city.",
                inputSchema: .object(properties: ["city": .string(description: "City")], required: ["city"]),
                effect: .readOnly
            ),
            output: ["text": "Clear, 20°C."]
        ),
        Self.gatedTool("calendar__create_event", "Create a calendar event.", effect: .sideEffecting),
        Self.gatedTool("mail__send_email", "Send an email.", effect: .destructive),
        Self.gatedTool("files__delete", "Delete a file or folder.", effect: .destructive),
        Self.gatedTool("notes__save", "Save a note.", effect: nil),
    ]

    private static func gatedTool(_ name: String, _ description: String, effect: ToolEffect?) -> ScriptedTool {
        ScriptedTool(
            ToolDefinition(
                name: name,
                description: description,
                inputSchema: .object(properties: [:], required: []),
                effect: effect
            ),
            output: ["ok": true]
        )
    }
}
