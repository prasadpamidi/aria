import Foundation
import Halyard

// MARK: - Server model fallback (A2)

extension HarnessHypotheses {
    /// A2: a server model that can't serve a turn hands it to the
    /// on-device model, which answers without running a tool twice.
    public static let cloudOutageFallsBack = Hypothesis(
        id: "A2",
        layer: .loop,
        claim: "A turn whose server model is out of quota, rate limited, offline or down is answered "
            + "by the on-device model, with history intact and no tool call run twice.",
        scripts: ConversationFixtures.cloudOutages
    ) { traces in
        var failing = 0
        var answered = 0
        var repeats = 0
        var broken = 0
        var evidence: [String] = []
        for trace in traces {
            if !trace.finalHistory.isIntact {
                broken += 1
            }
            for turn in trace.turns {
                let scripted = trace.script.turns[turn.index]
                // A tool the scripted model ran more often than the
                // turn calls it ran twice.
                if trace.script.providerRunsTools {
                    repeats += max(0, turn.probe.modelToolRuns.count - scripted.calls.count)
                }
                guard scripted.failsOnCall != nil, scripted.failure.isOutage else {
                    continue
                }
                failing += 1
                if turn.error == nil, !turn.answer.isEmpty {
                    answered += 1
                } else if evidence.count < 4 {
                    evidence
                        .append(
                            "\(trace.script.name) turn \(turn.index + 1): \((turn.error ?? "no answer").prefix(90))"
                        )
                }
            }
        }
        return Assessment(
            answered == failing && repeats == 0 && broken == 0 ? .holds : .fails,
            [
                Measurement("outage turns answered", Double(answered), unit: "of \(failing)"),
                Measurement("tool calls run twice", Double(repeats)),
                Measurement("scripts with history not intact", Double(broken), unit: "of \(traces.count)"),
            ],
            evidence: evidence
        )
    }
}
