import Foundation
import Halyard

// MARK: - Pinned tool bindings (G6)

extension HarnessHypotheses {
    /// G6: a grant covers the tool the user saw, not whatever the server
    /// later calls by that name.
    public static let changedToolAsksAgain = Hypothesis(
        id: "G6",
        layer: .loop,
        claim: "When a server rewrites a tool the user allowed for the conversation, the next call asks again "
            + "and the card says the tool changed; an unchanged tool and a read-only one do not ask.",
        scripts: ConversationFixtures.changedTools
    ) { traces in
        var expected = 0
        var askedAfterChange = 0
        var saidChanged = 0
        var unexpectedAsks = 0
        for trace in traces {
            for turn in trace.turns {
                let want = ConversationFixtures.pinningExpectedAsks[turn.index]
                let asks = turn.probe.approvalAsks.count
                if turn.index == 2 {
                    expected += 1
                    askedAfterChange += min(asks, 1)
                    saidChanged += turn.probe.changedToolAsks.count
                } else if asks != want {
                    unexpectedAsks += 1
                }
            }
        }
        return Assessment(
            askedAfterChange == expected && saidChanged == expected && unexpectedAsks == 0 ? .holds : .fails,
            [
                Measurement("rewritten tools asked about again", Double(askedAfterChange), unit: "of \(expected)"),
                Measurement("cards that said the tool changed", Double(saidChanged), unit: "of \(expected)"),
                Measurement(
                    "turns that asked when they should not, or did not when they should",
                    Double(unexpectedAsks)
                ),
            ]
        )
    }
}
