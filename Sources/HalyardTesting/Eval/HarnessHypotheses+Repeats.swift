import Foundation
import Halyard

// MARK: - Repeated replies (S17)

extension HarnessHypotheses {
    /// S17: on device the model falls into loops, copying its last reply
    /// (or the question) into every answer until a tool result changes
    /// the context, and each copy saved makes the next more likely. A
    /// copy should never show or be saved; a repeat that is the right
    /// answer (a second lookup, the same question again, a short thanks)
    /// should cost nothing.
    public static let repeatsAskedAgain = Hypothesis(
        id: "S17",
        layer: .loop,
        claim: "A reply that only repeats an earlier answer to another question is asked again before it shows; "
            + "a repeat that is the right answer costs no extra model call.",
        scripts: ConversationFixtures.repeatingReplies
    ) { traces in
        var repeating = 0
        var fixed = 0
        var extraOnOthers = 0
        var evidence: [String] = []
        for trace in traces {
            for turn in trace.turns {
                let scripted = trace.script.turns[turn.index]
                let expected = trace.script.providerRunsTools ? 1 : scripted.calls.count + 1
                let extra = turn.steps.count - expected
                guard scripted.repeatsOnce else {
                    extraOnOthers += max(0, extra)
                    if extra > 0, evidence.count < 4 {
                        evidence
                            .append(
                                "\(trace.script.name) turn \(turn.index + 1): \(extra) extra call(s) on a right repeat"
                            )
                    }
                    continue
                }
                repeating += 1
                if turn.answer == scripted.reply {
                    fixed += 1
                } else if evidence.count < 4 {
                    evidence.append("\(trace.script.name) turn \(turn.index + 1) showed: \(turn.answer.prefix(60))")
                }
            }
        }
        // The copying call is the scripted double's own and never reaches
        // the recorded model, so only extra calls on right repeats show.
        let holds = fixed == repeating && extraOnOthers == 0
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement("copies asked again", Double(fixed), unit: "of \(repeating)"),
                Measurement("extra calls on right repeats", Double(extraOnOthers)),
            ],
            evidence: evidence
        )
    }
}
