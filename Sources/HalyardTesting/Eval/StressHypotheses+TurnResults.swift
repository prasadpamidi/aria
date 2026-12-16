import Foundation
import Halyard

// MARK: - S13c: a turn's results fit the result share together

extension StressHypotheses {
    /// S13c: the tool results one turn fetched take no more than the
    /// result share of a request together, in the turn's own answer and
    /// in every later request.
    ///
    /// Each result is digested to the share on its own, so a turn that
    /// fetches four costs four shares, and the turn is saved that way.
    public static func turnResultsFitTheirShare(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S13c",
            layer: .context,
            claim: "The tool results one turn fetched fit the result share (25% of the window) together, "
                + "in that turn's answer and every later request.",
            scripts: scripts
        ) { traces in
            let limit = Double(Self.window.toolResultTokenLimit)
            var steps = 0
            var over: [String] = []
            var peak = 0
            for trace in traces {
                for turn in trace.turns {
                    for step in turn.steps where !step.toolResultTokensByTurn.isEmpty {
                        steps += 1
                        guard let (source, tokens) = step.toolResultTokensByTurn.max(by: { $0.value < $1.value }) else {
                            continue
                        }
                        peak = max(peak, tokens)
                        // Five percent over the share is the heuristic
                        // counters disagreeing, not a second result.
                        if Double(tokens) > limit * 1.05 {
                            over.append(
                                "\(trace.script.name), turn \(turn.index + 1): turn \(source + 1)'s results \(tokens) tokens"
                            )
                        }
                    }
                }
            }
            guard steps > 0 else {
                return Assessment(.inconclusive)
            }
            return Assessment(
                over.isEmpty ? .holds : .fails,
                [
                    Measurement("requests with a turn over the share", Double(over.count), unit: "of \(steps)"),
                    Measurement("result share", limit, unit: "tokens"),
                    Measurement("peak results from one turn", Double(peak), unit: "tokens"),
                ],
                evidence: Array(over.prefix(4))
            )
        }
    }
}
