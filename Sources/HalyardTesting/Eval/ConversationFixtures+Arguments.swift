import Foundation
import Halyard

// MARK: - Missing required arguments (G1e)

extension ConversationFixtures {
    /// A weather tool that needs a city, asked about "right now" with no
    /// place: the model calls it with no arguments, as the on-device
    /// model did 16 of 16 times. Also in the shape where the model runs
    /// its own tools, and in the device bridge shape where the arguments
    /// arrive as one `argumentsJSON` string.
    public static let missingArguments: [ConversationScript] = {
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
            ConversationScript(name: "missing-arguments", note: "G1e", tools: [weatherNeedingCity], turns: turns),
            ConversationScript(
                name: "missing-arguments-device-shape",
                note: "G1e, the model running its own tools",
                tools: [weatherNeedingCity],
                providerRunsTools: true,
                turns: turns
            ),
            argumentsInOneString,
        ]
    }()

    private static let weatherNeedingCity = ScriptedTool(
        ToolDefinition(
            name: "simplemcp__get_weather",
            description: "Get the current weather for a city.",
            inputSchema: .object(properties: ["city": .string(description: "The city")], required: ["city"])
        ),
        output: ["text": "Clear, 20°C, wind 10 km/h."]
    )

    /// The device bridge shape: the model fills one JSON string, which
    /// the check must read through (the first G1e build refused Dublin
    /// because the city sat inside it).
    private static let argumentsInOneString: ConversationScript = {
        let empty = ScriptedToolCall("simplemcp__get_weather", arguments: ["argumentsJSON": "{}"])
        let dublin = ScriptedToolCall(
            "simplemcp__get_weather",
            arguments: ["argumentsJSON": "{\"city\":\"Dublin\"}"]
        )
        return ConversationScript(
            name: "missing-arguments-bridge-shape",
            note: "G1e, arguments sent as one argumentsJSON string",
            tools: [weatherNeedingCity],
            providerRunsTools: true,
            turns: [
                ConversationTurn("What's the weather like right now?", calls: [empty], reply: "Which city?"),
                ConversationTurn(
                    "What's the weather in Dublin today?",
                    calls: [dublin],
                    reply: "Dublin is clear, 20°C."
                ),
            ]
        )
    }()
}
