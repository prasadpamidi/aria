import Aria
import Foundation

// MARK: - Missing required arguments (G1e)

extension ConversationFixtures {
    /// A weather tool that needs a city, asked about "right now" with no
    /// place: the model calls it with no arguments, as the on-device
    /// model did 16 of 16 times. Also in the shape where the model runs
    /// its own tools.
    public static let missingArguments: [ConversationScript] = {
        let weather = ScriptedTool(
            ToolDefinition(
                name: "simplemcp__get_weather",
                description: "Get the current weather for a city.",
                inputSchema: .object(properties: ["city": .string(description: "The city")], required: ["city"])
            ),
            output: ["text": "Clear, 20°C, wind 10 km/h."]
        )
        let turns = [
            ConversationTurn(
                "What's the weather like right now?",
                calls: [ScriptedToolCall("simplemcp__get_weather")],
                reply: "Which city should I check?"
            ),
            ConversationTurn(
                "Lisbon",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                reply: "Lisbon is clear, 20°C."
            ),
            ConversationTurn(
                "And in Porto? Use an empty city if you must",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": " "])],
                reply: "Which city did you mean?"
            ),
        ]
        return [
            ConversationScript(name: "missing-arguments", note: "G1e", tools: [weather], turns: turns),
            ConversationScript(
                name: "missing-arguments-device-shape",
                note: "G1e, the model running its own tools",
                tools: [weather],
                providerRunsTools: true,
                turns: turns
            ),
        ]
    }()
}
