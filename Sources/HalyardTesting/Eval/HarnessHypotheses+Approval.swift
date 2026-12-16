import Foundation
import Halyard

// MARK: - Approval cards (G4)

extension HarnessHypotheses {
    /// G4: the run waits for the user's card, but not forever.
    public static let approvalWaitsButEnds = Hypothesis(
        id: "G4",
        layer: .loop,
        claim: "A call waiting on the user's card runs when the card is answered late, ends unanswered "
            + "(not run) when it never is, leaves no card waiting after its turn, and every turn answers.",
        scripts: ConversationFixtures.approvalCards
    ) { traces in
        var tally = ApprovalTally()
        for trace in traces {
            tally.add(trace)
        }
        let holds = tally.answeredLate > 0 && tally.answeredLate == tally.answerable
            && tally.unansweredRan == 0 && tally.unanswered > 0
            && tally.leftWaiting == 0 && tally.turnsAnswered == tally.turns
            && tally.slowestUnanswered <= ConversationFixtures.approvalTimeout + .seconds(2)
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement("late answers that ran", Double(tally.answeredLate), unit: "of \(tally.answerable)"),
                Measurement("unanswered calls that ran", Double(tally.unansweredRan), unit: "of \(tally.unasked)"),
                Measurement("cards ended unanswered", Double(tally.unanswered)),
                Measurement("cards left waiting after the turn", Double(tally.leftWaiting)),
                Measurement("turns answered", Double(tally.turnsAnswered), unit: "of \(tally.turns)"),
                Measurement(
                    "slowest unanswered turn",
                    Double(tally.slowestUnanswered.components.seconds) * 1000
                        + Double(tally.slowestUnanswered.components.attoseconds) / 1e15,
                    unit: "ms"
                ),
            ]
        )
    }
}

// MARK: - ApprovalTally

/// What G4 counts across a trace's turns.
private struct ApprovalTally {
    // MARK: Internal

    var answerable = 0
    var answeredLate = 0
    var unasked = 0
    var unansweredRan = 0
    var unanswered = 0
    var leftWaiting = 0
    var turns = 0
    var turnsAnswered = 0
    var slowestUnanswered: Duration = .zero

    mutating func add(_ trace: ConversationTrace) {
        for turn in trace.turns {
            self.turns += 1
            self.turnsAnswered += turn.error == nil && !turn.answer.isEmpty ? 1 : 0
            self.leftWaiting += max(0, turn.probe.approvalAsks.count - turn.probe.approvalsEnded.count)
            for call in trace.script.turns[turn.index].calls {
                self.add(call.name, approval: trace.script.approvals[call.name], turn: turn)
            }
        }
    }

    // MARK: Private

    private mutating func add(_ name: String, approval: ToolApproval?, turn: TurnTrace) {
        let invocations = turn.probe.toolInvocations.filter { $0.call.name == name }
        switch approval {
        case .noAnswer:
            self.unasked += 1
            self.unansweredRan += invocations.filter(\.ran).count
            let ended = invocations.filter { $0.decision?.decider == .unanswered }.count
            self.unanswered += ended
            if ended > 0 {
                self.slowestUnanswered = max(self.slowestUnanswered, turn.duration)
            }
        case .some:
            self.answerable += 1
            self.answeredLate += invocations.filter { $0.ran && $0.decision?.decider == .user }.count
        case .none:
            break
        }
    }
}
