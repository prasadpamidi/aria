import Aria
import Foundation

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
