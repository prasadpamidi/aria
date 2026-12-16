import Foundation
import Halyard

// MARK: - Device conditions (D2)

extension ConversationFixtures {
    /// A chat on a phone that warms up, goes into Low Power Mode and,
    /// once, overheats, with facts stated along the way so extraction
    /// and summaries have work to do.
    public static let hotPhone = ConversationScript(
        name: "hot-phone",
        note: "Sixteen turns through nominal, serious, Low Power and one critical turn.",
        tools: [Self.weather],
        turns: (0..<16).map { index in
            let conditions: DeviceConditions =
                switch index {
                case 10:
                    DeviceConditions(thermal: .critical)
                case _ where index % 4 == 1:
                    DeviceConditions(thermal: .serious)
                case _ where index % 4 == 2:
                    DeviceConditions(thermal: .fair, lowPower: true)
                default:
                    .normal
                }
            return index % 4 == 3
                ? ConversationTurn(
                    "What's the weather in Lisbon today?",
                    calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                    reply: "Clear in Lisbon.",
                    conditions: conditions
                )
                : ConversationTurn(
                    "I'm vegetarian and I cycle to work, note \(index)",
                    reply: "Noted.",
                    conditions: conditions
                )
        }
    )
}
