import Foundation
import Halyard

// MARK: - Offline turns (D5)

extension ConversationFixtures {
    /// A chat that loses the network for three turns and gets it back:
    /// an MCP weather tool that needs the network and a local timer
    /// that doesn't. Offline, the model asks only for the timer.
    public static let offlineTurns = ConversationScript(
        name: "offline-turns",
        note: "Online, offline for three turns, online again; one network tool and one local one.",
        tools: [Self.networkWeather, Self.localTimer],
        turns: (0..<8).map { index in
            let offline = (3...5).contains(index)
            let conditions = DeviceConditions(network: offline ? .offline : .online)
            if index.isMultiple(of: 2), !offline {
                return ConversationTurn(
                    "What's the weather in Lisbon?",
                    calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                    reply: "Clear in Lisbon.",
                    conditions: conditions
                )
            }
            return ConversationTurn(
                offline ? "Set a timer for 10 minutes, and how's the weather?" : "Set a timer for 10 minutes",
                calls: [ScriptedToolCall("device__set_timer", arguments: ["minutes": 10])],
                reply: offline ? "Timer set. The weather needs a connection." : "Timer set.",
                conditions: conditions
            )
        }
    )

    /// `weather`, declared as needing the network, as an MCP bridge
    /// tool should be.
    public static let networkWeather = ScriptedTool(
        ToolDefinition(
            name: "simplemcp__get_weather",
            description: "Get the current weather for a city.",
            inputSchema: .object(properties: ["city": .string(description: "City name")], required: ["city"]),
            effect: .readOnly,
            requiresNetwork: true
        ),
        output: ["text": "Clear, 20°C, wind 10 km/h."]
    )

    /// A tool that runs on the device.
    public static let localTimer = ScriptedTool(
        ToolDefinition(
            name: "device__set_timer",
            description: "Set a timer on this device.",
            inputSchema: .object(properties: ["minutes": .integer(description: "Minutes")], required: ["minutes"]),
            requiresNetwork: false
        ),
        output: ["text": "Timer set."]
    )
}
