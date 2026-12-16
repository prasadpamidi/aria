import Foundation
import Halyard

// MARK: - Real token counts (A1)

extension ConversationFixtures {
    /// A 24-turn chat whose model reports what each request really
    /// cost (`ReferenceTokenizer`): short and long messages, long
    /// replies, Avyra's tool surface and a large notes search every
    /// third turn, so requests vary in size and in their mix of prose,
    /// tools and results the way a day of chat does.
    public static let realTokenCounts: [ConversationScript] = [
        ConversationScript(
            name: "real-token-counts",
            note: "The model reports each request's input tokens; prose is denser and schemas cheaper than the heuristic thinks.",
            tools: Self.surface + [Self.notesSearch],
            reportsUsage: true,
            turns: Self.tokenCountTurns
        ),
    ]

    static let tokenCountTurns: [ConversationTurn] = (0..<24).map { index in
        let topic = Self.tokenCountTopics[index % Self.tokenCountTopics.count]
        let detail = String(
            repeating: "I want to get the \(topic) right this week, with the details in order. ",
            count: 1 + (index * 7) % 6
        )
        let reply = String(
            repeating: "Here is how to handle the \(topic): keep it simple and check back tomorrow. ",
            count: 1 + (index * 5) % 5
        )
        guard index % 3 == 2 else {
            return ConversationTurn("Help me with the \(topic). " + detail, reply: reply)
        }
        return ConversationTurn(
            "Search my notes for the \(topic). " + detail,
            calls: [ScriptedToolCall("notes__search", arguments: ["query": .string(topic)])],
            reply: reply
        )
    }

    private static let tokenCountTopics = [
        "trip plan", "budget review", "team offsite", "garden layout",
        "reading list", "kitchen remodel", "marathon training", "tax filing",
    ]
}
