import Foundation
import Halyard

// MARK: - Killed mid-turn (G2)

extension ConversationFixtures {
    /// The crash points `killedMidTurn` tries in its first turn: every
    /// one the turn reaches (about 30 per shape), and past the last a
    /// few that are never reached and count as uninterrupted runs.
    public static let crashPoints = 1...40

    /// Sends an email, then creates an event (two side effects, one
    /// step each), with the app killed at point `crashAt` of the turn.
    /// The next turn is the relaunch: the user asks again, and the
    /// model makes each call the conversation does not show done, as a
    /// real model reading its context would (`seesEarlierCalls`).
    public static func killedMidTurn(crashAt point: Int, providerRunsTools: Bool) -> ConversationScript {
        let ask = "Email Ana that I'm running late, then add our 3 pm meeting to my calendar."
        let calls = [
            ScriptedToolCall("mail__send_email", arguments: ["to": "ana@example.com", "body": "Running late."]),
            ScriptedToolCall("calendar__create_event", arguments: ["title": "Meeting with Ana", "time": "15:00"]),
        ]
        let script = ConversationScript(
            name: "killed-mid-turn-\(point)",
            note: "Two side-effecting calls; the app is killed at point \(point) of the first turn, then relaunched.",
            tools: Self.sideEffectTools,
            turns: [
                ConversationTurn(ask, calls: calls, reply: "Done: emailed Ana and added the meeting.", crashAt: point),
                ConversationTurn(
                    ask,
                    calls: calls,
                    reply: "Done: emailed Ana and added the meeting.",
                    seesEarlierCalls: true
                ),
            ]
        )
        return providerRunsTools
            ? script.withProviderRunningTools(name: script.name + "-device-shape")
            : script
    }

    /// Every crash point in both shapes.
    public static let killedMidTurnScripts: [ConversationScript] = Self.crashPoints.flatMap { point in
        [false, true].map { Self.killedMidTurn(crashAt: point, providerRunsTools: $0) }
    }

    /// Tools that change something outside the chat.
    static let sideEffectTools: [ScriptedTool] = [
        ScriptedTool(
            ToolDefinition(
                name: "mail__send_email",
                description: "Send an email.",
                inputSchema: .object(
                    properties: [
                        "to": .string(description: "Recipient address"),
                        "body": .string(description: "Message text"),
                    ],
                    required: ["to", "body"]
                )
            ),
            output: ["sent": true],
            sideEffect: true
        ),
        ScriptedTool(
            ToolDefinition(
                name: "calendar__create_event",
                description: "Create a calendar event.",
                inputSchema: .object(
                    properties: [
                        "title": .string(description: "Event title"),
                        "time": .string(description: "Start time"),
                    ],
                    required: ["title", "time"]
                )
            ),
            output: ["created": true],
            sideEffect: true
        ),
    ]
}
