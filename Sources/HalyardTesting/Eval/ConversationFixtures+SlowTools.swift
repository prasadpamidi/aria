import Foundation
import Halyard

// MARK: - Slow and failing tools (G1)

extension ConversationFixtures {
    /// The per-call timeout the slow-tool scripts run under: short, so
    /// the eval stays fast; the slow tool takes eight times as long.
    public static let slowToolTimeout: Duration = .milliseconds(250)

    /// How long the slow tool takes to return.
    public static let slowToolDelay: Duration = .seconds(2)

    /// One tool that hangs, one that throws, and the weather tool.
    static let slowAndFailingToolSet: [ScriptedTool] = [
        ScriptedTool(
            ToolDefinition(
                name: "hub__calendar_sync",
                description: "Sync the calendar from the server.",
                inputSchema: .object(properties: [:], required: [])
            ),
            output: .object(["synced": .integer(12)]),
            delay: Self.slowToolDelay
        ),
        ScriptedTool(
            ToolDefinition(
                name: "hub__mail_search",
                description: "Search the mailbox.",
                inputSchema: .object(
                    properties: ["query": .string(description: "What to search for")],
                    required: ["query"]
                )
            ),
            output: .object([:]),
            failure: "Authentication required"
        ),
        Self.weather,
    ]

    /// A tool that hangs past the timeout and one that throws, each
    /// followed by an ordinary turn, in both shapes: Halyard running the
    /// tools, and the model running them itself as FoundationModels
    /// does (G1).
    public static let slowAndFailingTools: [ConversationScript] = {
        let script = ConversationScript(
            name: "slow-and-failing-tools",
            note: "One tool hangs past the timeout and one throws; the turns after are ordinary.",
            tools: Self.slowAndFailingToolSet,
            toolTimeout: Self.slowToolTimeout,
            turns: [
                ConversationTurn(
                    "Sync my calendar",
                    calls: [ScriptedToolCall("hub__calendar_sync")],
                    reply: "The calendar sync didn't finish in time."
                ),
                ConversationTurn(
                    "Find the email from Ana",
                    calls: [ScriptedToolCall("hub__mail_search", arguments: ["query": "Ana"])],
                    reply: "The mail search failed: authentication required."
                ),
                ConversationTurn(
                    "What's the weather in Lisbon?",
                    calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                    reply: "Sunny in Lisbon."
                ),
            ]
        )
        return [script, script.withProviderRunningTools(name: script.name + "-device-shape")]
    }()
}
