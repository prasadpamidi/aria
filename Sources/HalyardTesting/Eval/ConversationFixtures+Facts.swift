import Foundation
import Halyard

// MARK: - Facts that change (F2b)

extension ConversationFixtures {
    /// The user and a friend each move, beside facts that hold several
    /// values at once (two allergies): only the mover's old address
    /// should go.
    public static let factsThatChange = ConversationScript(
        name: "facts-that-change",
        note: "Supersession replaces one person's single-valued fact, nothing else.",
        turns: [
            ConversationTurn("I live in Dublin, CA", expect: TurnExpectation(factsProposed: ["dublin"])),
            ConversationTurn("Sam lives in Denver", expect: TurnExpectation(factsProposed: ["denver"])),
            ConversationTurn("I'm allergic to peanuts", expect: TurnExpectation(factsProposed: ["peanuts"])),
            ConversationTurn("Oh, I'm allergic to shellfish", expect: TurnExpectation(factsProposed: ["shellfish"])),
            ConversationTurn(
                "Actually I moved to Austin last week",
                expect: TurnExpectation(factsProposed: ["austin"])
            ),
            ConversationTurn("Sam moved to Boston", expect: TurnExpectation(factsProposed: ["boston"])),
            ConversationTurn("Thanks, that's all"),
        ]
    )
}

// MARK: - Facts on summary turns (M5c)

extension ConversationFixtures {
    /// Two facts in one message, sent on turns where the history is long
    /// enough to be summarized: a summary, an extraction and a check per
    /// fact would be four hidden calls on one turn.
    public static let factsOnSummaryTurns: ConversationScript = {
        var turns = (1...8).map { ConversationTurn("Tell me one thing about topic \($0)") }
        turns.append(ConversationTurn(
            "I'm vegetarian. I live in Lisbon",
            expect: TurnExpectation(factsProposed: ["vegetarian", "lisbon"])
        ))
        turns.append(ConversationTurn("Tell me about tide pools"))
        turns.append(ConversationTurn(
            "My name is Ana. I'm allergic to peanuts",
            expect: TurnExpectation(factsProposed: ["ana", "peanuts"])
        ))
        return ConversationScript(
            name: "facts-on-summary-turns",
            note: "Two facts a message on turns that also summarize.",
            turns: turns
        )
    }()
}
