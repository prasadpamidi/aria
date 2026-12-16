import Foundation
import Halyard

// MARK: - Routing (A3)

extension ConversationFixtures {
    /// A chat whose app has Private Cloud Compute (a 32K window) besides
    /// the on-device model: a cool first turn, then hot, offline, Low
    /// Power and critical turns, then cool turns whose conversation no
    /// longer fits 4K, and an offline turn among them. Each user message
    /// is long (about 500 tokens), so the conversation outgrows the
    /// on-device window by turn 6.
    public static let routedTurns: [ConversationScript] = [
        ConversationScript(
            name: "routed-turns",
            note: "On device, Private Cloud Compute or offline, by heat, battery, network and size.",
            tools: [Self.weather],
            serverModelWindow: 32768,
            turns: Self.routingTurns
        ),
    ]

    static let routingTurns: [ConversationTurn] = {
        let plan: [(DeviceConditions, ModelTier?)] = [
            (.normal, .onDevice),
            (DeviceConditions(thermal: .serious), .privateCloud),
            (DeviceConditions(network: .offline), .onDevice),
            (DeviceConditions(lowPower: true), .privateCloud),
            (DeviceConditions(thermal: .critical), .privateCloud),
            // Right at the edge of 4K: either tier will do.
            (.normal, nil),
            (.normal, .privateCloud),
            (.normal, .privateCloud),
            (DeviceConditions(network: .offline), .onDevice),
            (.normal, .privateCloud),
        ]
        return plan.enumerated().map { index, step in
            let topic = Self.routingTopics[index % Self.routingTopics.count]
            let detail = String(
                repeating: "Keep the \(topic) details in mind for the rest of this trip, they matter. ",
                count: 26
            )
            return ConversationTurn(
                "Turn \(index + 1) notes on \(topic): " + detail,
                reply: "Noted the \(topic) for turn \(index + 1). "
                    + String(repeating: "I'll keep it in mind. ", count: 16),
                conditions: step.0,
                expectsTier: step.1
            )
        }
    }()

    private static let routingTopics = [
        "Lisbon hotel", "Porto train", "Sintra day trip", "Douro wine tour", "Coimbra library",
        "Algarve beaches", "Évora temple", "Braga cathedral", "Madeira flight", "Azores whale watch",
    ]
}
