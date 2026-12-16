import Foundation
import Halyard

// MARK: - Device conditions (D2)

extension HarnessHypotheses {
    /// The reply cap a hot or Low Power turn may send (D2).
    public static let constrainedReplyCap = DeviceAdaptation.standard.constrainedReplyTokens

    /// D2: a hot or Low Power phone spends less, and a critically hot
    /// one does not generate at all.
    public static let deviceConditionsShapeTurn = Hypothesis(
        id: "D2",
        layer: .cost,
        claim: "A serious-heat or Low Power turn caps replies at \(constrainedReplyCap) tokens, a serious-heat turn "
            + "leaves fact extraction to a later turn that catches it up, and a critical turn runs no model and is "
            + "refused so the app can offer the cloud.",
        scripts: [ConversationFixtures.hotPhone]
    ) { traces in
        var tally = DeviceTally()
        for trace in traces {
            tally.add(trace)
        }
        let holds = tally.extractedWhenHot == 0 && tally.extracted == tally.runnable && tally.uncappedWhenHot == 0
            && tally.callsWhenCritical == 0 && tally.refused == tally.critical && tally.answered == tally.runnable
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement("extractions on serious-heat turns", Double(tally.extractedWhenHot)),
                Measurement(
                    "turn messages extracted, then or later",
                    Double(tally.extracted),
                    unit: "of \(tally.runnable)"
                ),
                Measurement(
                    "requests over the \(constrainedReplyCap)-token cap when hot or in Low Power",
                    Double(tally.uncappedWhenHot),
                    unit: "of \(tally.hotRequests)"
                ),
                Measurement("model calls on critical turns", Double(tally.callsWhenCritical)),
                Measurement(
                    "critical turns refused for the cloud",
                    Double(tally.refused),
                    unit: "of \(tally.critical)"
                ),
                Measurement("other turns answered", Double(tally.answered), unit: "of \(tally.runnable)"),
            ],
            evidence: tally.evidence
        )
    }
}

// MARK: - DeviceTally

/// What D2 counts across traces.
private struct DeviceTally {
    var extractedWhenHot = 0
    var extracted = 0
    var hotRequests = 0
    var uncappedWhenHot = 0
    var callsWhenCritical = 0
    var critical = 0
    var refused = 0
    var runnable = 0
    var answered = 0
    var evidence: [String] = []

    mutating func add(_ trace: ConversationTrace) {
        let adaptation = DeviceAdaptation.standard
        for turn in trace.turns {
            let conditions = trace.script.turns[turn.index].conditions ?? .normal
            if adaptation.refuses(conditions) {
                self.critical += 1
                self.callsWhenCritical += turn.steps.count
                if turn.steps.isEmpty, turn.error?.contains(DeviceAdaptation.refusalMessage) == true {
                    self.refused += 1
                } else {
                    self.evidence.append("turn \(turn.index + 1) critical: \(turn.steps.count) model calls")
                }
                continue
            }
            self.runnable += 1
            if !turn.answer.isEmpty, turn.error == nil {
                self.answered += 1
            }
            let extractions = turn.probe.auxiliaryCalls["extract"] ?? 0
            self.extracted += extractions
            if conditions.thermal >= .serious {
                self.extractedWhenHot += extractions
            }
            guard adaptation.isConstrained(conditions) else {
                continue
            }
            self.hotRequests += turn.steps.count
            let uncapped = turn.steps.filter { ($0.replyCap ?? .max) > HarnessHypotheses.constrainedReplyCap }
            self.uncappedWhenHot += uncapped.count
            if conditions.thermal >= .serious && extractions > 0 || !uncapped.isEmpty, self.evidence.count < 4 {
                self.evidence.append(
                    "turn \(turn.index + 1) constrained: \(extractions) extractions, \(uncapped.count) uncapped"
                )
            }
        }
    }
}
