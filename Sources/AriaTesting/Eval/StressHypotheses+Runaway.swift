import Aria
import Foundation

// MARK: - S15b: runaway turns still answer

extension StressHypotheses {
    /// S15b: a turn whose model call runs away (no text, no tool call,
    /// then `contextWindowExceeded`) still gets its answer, and its
    /// tool when it needs one.
    ///
    /// On the Mac about one tool turn in six generated unseen for
    /// 70–90 s and then failed at 4,096 tokens from a start under 700,
    /// with the reply capped; the same request sent again answered in
    /// a few seconds. The scripted model fails the same way, the
    /// number of times the script says, then plays the turn.
    public static func runawayTurnsAnswer(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S15b",
            layer: .tools,
            claim: "A turn whose model call runs away before showing anything still gets its answer, "
                + "and its tool when it needs one.",
            scripts: scripts
        ) { traces in
            var runaways = 0
            var answered = 0
            var toolTurns = 0
            var toolCalled = 0
            var evidence: [String] = []
            for trace in traces {
                for turn in trace.turns where trace.script.turns[turn.index].runsAway > 0 {
                    let scripted = trace.script.turns[turn.index]
                    runaways += 1
                    let ok = turn.error == nil && !turn.answer.isEmpty
                    answered += ok ? 1 : 0
                    if !ok {
                        evidence.append("\(trace.script.name), turn \(turn.index + 1): \(turn.error ?? "no answer")")
                    }
                    guard let tool = scripted.calls.first?.name else {
                        continue
                    }
                    toolTurns += 1
                    toolCalled += turn.toolsCalled.contains(tool) ? 1 : 0
                }
            }
            guard runaways > 0 else {
                return Assessment(.inconclusive)
            }
            return Assessment(
                answered == runaways && toolCalled == toolTurns ? .holds : .fails,
                [
                    Measurement("runaway turns answered", Double(answered), unit: "of \(runaways)"),
                    Measurement("tool called", Double(toolCalled), unit: "of \(toolTurns)"),
                ],
                evidence: Array(evidence.prefix(4))
            )
        }
    }
}
