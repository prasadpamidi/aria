import Foundation
import Halyard

// MARK: - Repeated replies (S17)

extension ConversationFixtures {
    /// Topic turns whose first model call copies the last plain reply,
    /// as the device model does in a loop, beside turns whose repeated
    /// answer is right: the same weather after a second lookup, the same
    /// question asked again, a short thanks. Also in the shape where the
    /// model runs its own tools.
    public static let repeatingReplies: [ConversationScript] = {
        let weather = "Clear, 20°C, wind 10 km/h."
        let glaciers = "Glaciers are slow rivers of ice that carve valleys."
        let turns = [
            ConversationTurn("Hello there", reply: "Hi! What would you like to talk about?"),
            ConversationTurn("Tell me something about glaciers", reply: glaciers, repeatsOnce: true),
            ConversationTurn(
                "What's the weather in Lisbon?",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                reply: weather
            ),
            ConversationTurn(
                "Tell me something about jazz",
                reply: "Jazz grew out of New Orleans around 1900.",
                repeatsOnce: true
            ),
            ConversationTurn(
                "And the weather in Porto?",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Porto"])],
                reply: weather
            ),
            ConversationTurn(
                "Tell me something about chess openings",
                reply: "The Sicilian answers 1.e4 with c5.",
                repeatsOnce: true
            ),
            ConversationTurn("Tell me something about glaciers", reply: glaciers),
            ConversationTurn("Thanks!", reply: "Anytime."),
            ConversationTurn("Thanks again!", reply: "Anytime."),
        ]
        let script = ConversationScript(
            name: "repeating-replies",
            note: "Three topic turns whose first reply copies the last one; repeats that are right stand.",
            tools: [Self.weather],
            turns: turns
        )
        return [script, script.withProviderRunningTools(name: "repeating-replies-device-shape")]
    }()
}
