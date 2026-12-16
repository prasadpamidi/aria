import Foundation
import Halyard

// MARK: - Replies cut off by the window (D3b)

extension HarnessHypotheses {
    /// D3b: a reply the window cut off after the user saw part of it
    /// ends there; the turn is not lost.
    public static let cutOffReplyKept = Hypothesis(
        id: "D3b",
        layer: .loop,
        claim: "A reply that overflows the window after part of it was shown ends with that part, "
            + "not an error, with no resend, and the turn's tool results are kept.",
        scripts: ConversationFixtures.cutOffReplies
    ) { traces in
        var cut = 0
        var kept = 0
        var resent = 0
        var orphaned = 0
        var evidence: [String] = []
        for trace in traces {
            for turn in trace.turns where trace.script.turns[turn.index].failure.showsText
                && trace.script.turns[turn.index].failsOnCall != nil {
                cut += 1
                if turn.error == nil, !turn.answer.isEmpty {
                    kept += 1
                } else if evidence.count < 4 {
                    evidence
                        .append(
                            "\(trace.script.name) turn \(turn.index + 1): \((turn.error ?? "no answer").prefix(90))"
                        )
                }
                let scripted = trace.script.providerRunsTools ? 1 : trace.script.turns[turn.index].calls.count + 1
                resent = max(resent, turn.steps.count - scripted)
            }
            // The next turn's request must not carry a result whose call
            // was dropped.
            orphaned += trace.turns.flatMap(\.steps).reduce(0) { $0 + $1.orphanedToolResults }
        }
        return Assessment(
            kept == cut && resent <= 0 && orphaned == 0 ? .holds : .fails,
            [
                Measurement("cut-off replies kept", Double(kept), unit: "of \(cut)"),
                Measurement("most extra model calls in a turn", Double(max(0, resent))),
                Measurement("orphaned tool results in later requests", Double(orphaned)),
            ],
            evidence: evidence
        )
    }
}
