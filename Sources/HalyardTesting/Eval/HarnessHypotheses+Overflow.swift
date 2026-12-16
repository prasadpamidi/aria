import Foundation
import Halyard

// MARK: - Overflow recovery (D3)

extension HarnessHypotheses {
    /// D3: an overflow or empty response is a normal event on a 4K
    /// window, not the end of the turn.
    public static let overflowRecovered = Hypothesis(
        id: "D3",
        layer: .loop,
        claim: "A turn whose model call overflows the window or comes back empty still answers, "
            + "with at most one resend, whether Halyard or the model runs the tools and with or without tools offered.",
        scripts: ConversationFixtures.overflowRecovery
    ) { traces in
        var failing = 0
        var answered = 0
        var extraCalls = 0
        var evidence: [String] = []
        for trace in traces {
            for turn in trace.turns where trace.script.turns[turn.index].failsOnCall != nil {
                failing += 1
                if turn.error == nil, !turn.answer.isEmpty {
                    answered += 1
                } else if evidence.count < 4 {
                    evidence
                        .append(
                            "\(trace.script.name) turn \(turn.index + 1): \((turn.error ?? "no answer").prefix(90))"
                        )
                }
                // Calls the scripted model recorded beyond its scenes:
                // more than one resend shows here.
                let scripted = trace.script.providerRunsTools ? 1 : trace.script.turns[turn.index].calls.count + 1
                extraCalls = max(extraCalls, turn.steps.count - scripted)
            }
        }
        return Assessment(
            answered == failing && extraCalls <= 1 ? .holds : .fails,
            [
                Measurement("failing turns answered", Double(answered), unit: "of \(failing)"),
                Measurement("most extra model calls in a turn", Double(extraCalls)),
            ],
            evidence: evidence
        )
    }
}
