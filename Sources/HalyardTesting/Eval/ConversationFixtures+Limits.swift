import Foundation
import Halyard

// MARK: - Turn limits (D1)

extension ConversationFixtures {
    /// Turns that want more model calls than a phone should spend on
    /// one answer: eight lookups in a row, and a real tool that keeps
    /// failing while the model keeps retrying it. Run inside a long
    /// chat, so summaries and fact extraction share the turns' budget.
    public static let busyTurns = ConversationScript(
        name: "busy-turns",
        note: "Eight lookups in one turn and a failing tool retried, among ordinary turns.",
        tools: [Self.weather] + Self.auditExtraTools.filter { $0.definition.name == "web__fetch" },
        turns: (0..<12).map { index in
            switch index % 4 {
            case 1:
                ConversationTurn(
                    "Check the weather in all eight cities on my trip",
                    calls: Self.tripCities.map { ScriptedToolCall(
                        "simplemcp__get_weather",
                        arguments: ["city": .string($0)]
                    ) },
                    reply: "Here is the weather for your trip."
                )
            case 3:
                ConversationTurn(
                    "Open the trip page I saved",
                    calls: Array(
                        repeating: ScriptedToolCall("web__fetch", arguments: ["url": "trip.example"]),
                        count: 6
                    ),
                    reply: "I couldn't open the page: it seems to be offline."
                )
            default:
                ConversationTurn(
                    "I'm packing light for the trip, note \(index)",
                    reply: "Noted."
                )
            }
        }
    )

    static let tripCities = ["Lisbon", "Porto", "Madrid", "Seville", "Rome", "Florence", "Vienna", "Prague"]
}
