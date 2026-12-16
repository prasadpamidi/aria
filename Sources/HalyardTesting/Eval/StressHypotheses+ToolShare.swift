import Foundation
import Halyard

// MARK: - S15: tools fit their share

extension StressHypotheses {
    /// S15: tool definitions never take more than the budget's tool
    /// share, whatever the server writes, and a turn that names its
    /// tool is still offered it.
    ///
    /// Selection capped Avyra at six tools but never priced them, and
    /// six tools written the way MCP servers and Avyra's bridge write
    /// them cost more than the whole share (4,021 tokens against
    /// 1,198). On device the window was also filled from the other
    /// side, by a reply that never stopped; `FoundationModelsProvider`
    /// caps replies for that, and `StressDeviceTests` measures it.
    public static func toolsFitTheirShare(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S15",
            layer: .context,
            claim: "Tool definitions stay within their share of the window (40%), however verbose the server, "
                + "and a turn that names its tool is still offered it.",
            scripts: scripts
        ) { traces in
            let figures = ToolShareFigures(traces, limit: Self.window.toolTokenLimit)
            guard figures.steps > 0 else {
                return Assessment(.inconclusive)
            }
            return Assessment(
                figures.over.isEmpty && figures.missing.isEmpty ? .holds : .fails,
                [
                    Measurement(
                        "requests over the tool share",
                        Double(figures.over.count),
                        unit: "of \(figures.steps)"
                    ),
                    Measurement("tool share", Double(figures.limit), unit: "tokens"),
                    Measurement("peak tool tokens", Double(figures.peak)),
                    Measurement(
                        "named tool offered",
                        Double(figures.named - figures.missing.count),
                        unit: "of \(figures.named)"
                    ),
                ],
                evidence: Array((figures.over.prefix(3) + figures.missing.prefix(3)).map(\.self))
            )
        }
    }
}

// MARK: - ToolShareFigures

/// What S15 counts across a set of traces.
private struct ToolShareFigures {
    // MARK: Lifecycle

    init(_ traces: [ConversationTrace], limit: Int) {
        self.limit = limit
        let episodes = StressFixtures.manyToolsEpisodes
        for trace in traces {
            for turn in trace.turns {
                for step in turn.steps {
                    self.steps += 1
                    self.peak = max(self.peak, step.toolDefinitionTokens)
                    if step.toolDefinitionTokens > limit {
                        self.over.append(
                            "\(trace.script.name) turn \(turn.index + 1): \(step.toolDefinitionTokens) tokens "
                                + "for \(step.toolNames.count) tools"
                        )
                    }
                }
                // Openers only: a follow-up that doesn't name its
                // service is T1's case, measured by T3.
                let opens = turn.index == 0
                    || (turn.index < episodes.count && episodes[turn.index] != episodes[turn.index - 1])
                guard opens else {
                    continue
                }
                self.named += trace.script.turns[turn.index].expect.toolsOffered.count
                for failure in turn.expectationFailures where failure.hasPrefix("tool not offered") {
                    self.missing.append("\(trace.script.name) turn \(turn.index + 1): \(failure)")
                }
            }
        }
    }

    // MARK: Internal

    let limit: Int
    var steps = 0
    var peak = 0
    var named = 0
    var over: [String] = []
    var missing: [String] = []
}
