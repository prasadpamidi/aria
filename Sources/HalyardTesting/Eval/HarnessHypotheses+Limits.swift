import Foundation
import Halyard

// MARK: - Turn limits (D1)

extension HarnessHypotheses {
    /// The model calls a phone may spend on one answer.
    public static let turnModelCallBudget = 8

    /// D1: a turn that wants more than its budget still answers, and
    /// the hidden calls are part of the count.
    public static let turnEndsAtLimitWithAnswer = Hypothesis(
        id: "D1",
        layer: .cost,
        claim: "A turn that wants more model calls than its budget (\(turnModelCallBudget), hidden ones included) "
            + "ends at the limit with an answer, not an error.",
        scripts: [ConversationFixtures.busyTurns]
    ) { traces in
        let turns = traces.flatMap(\.turns)
        let calls = turns.map { $0.steps.count + $0.auxiliaryCallCount }
        let over = turns.filter { $0.steps.count + $0.auxiliaryCallCount > Self.turnModelCallBudget }
        let unanswered = turns.filter { $0.answer.isEmpty || $0.error != nil }
        let holds = over.isEmpty && unanswered.isEmpty
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement("turns over the budget", Double(over.count), unit: "of \(turns.count)"),
                Measurement("most model calls in a turn", Double(calls.max() ?? 0)),
                Measurement("turns without an answer", Double(unanswered.count)),
            ],
            evidence: over.prefix(3).map { turn in
                "turn \(turn.index + 1): \(turn.steps.count) answer calls + \(turn.auxiliaryCallCount) hidden"
            } + unanswered.prefix(3).map { "turn \($0.index + 1): \(($0.error ?? "no answer").prefix(80))" }
        )
    }
}
