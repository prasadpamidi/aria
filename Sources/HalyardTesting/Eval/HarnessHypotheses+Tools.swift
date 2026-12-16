import Foundation
import Halyard

// MARK: - One tool path (G1)

extension HarnessHypotheses {
    /// G1: every tool call gets the same safeguards, whoever runs it.
    ///
    /// Halyard's loop runs each call under `AgentConfig.toolTimeout` and
    /// turns a thrown error into a failed result the model reads.
    /// FoundationModels runs tools inside its own session, where none of
    /// that applied: a hung server held the turn as long as it hung, and
    /// a tool that threw ended the model's response, so the turn failed.
    public static let toolSafeguardsEverywhere = Hypothesis(
        id: "G1",
        layer: .loop,
        claim: "A tool that hangs or fails ends as a failed result within the timeout and the turn still answers, "
            + "whether Halyard or the model runs it.",
        scripts: ConversationFixtures.slowAndFailingTools
    ) { traces in
        var turns = 0
        var answered = 0
        var inTime = 0
        var slowest: Duration = .zero
        var calls = 0
        var piped = 0
        var evidence: [String] = []
        for trace in traces {
            let limit = (trace.script.toolTimeout ?? .seconds(60)) + .seconds(1)
            for turn in trace.turns where !trace.script.turns[turn.index].calls.isEmpty {
                turns += 1
                calls += trace.script.turns[turn.index].calls.count
                piped += turn.probe.pipelineCalls.count
                slowest = max(slowest, turn.duration)
                let didAnswer = turn.error == nil && !turn.answer.isEmpty
                answered += didAnswer ? 1 : 0
                inTime += turn.duration <= limit ? 1 : 0
                if !didAnswer {
                    evidence.append("\(trace.script.name) turn \(turn.index + 1): \(turn.error ?? "no answer")")
                } else if turn.duration > limit {
                    evidence.append("\(trace.script.name) turn \(turn.index + 1): took \(turn.duration)")
                }
            }
        }
        return Assessment(
            answered == turns && inTime == turns && piped == calls ? .holds : .fails,
            [
                Measurement("tool calls through the pipeline", Double(piped), unit: "of \(calls)"),
                Measurement("tool turns answered", Double(answered), unit: "of \(turns)"),
                Measurement("tool turns within the timeout + 1 s", Double(inTime), unit: "of \(turns)"),
                Measurement("slowest tool turn", Self.seconds(slowest), unit: "s"),
            ],
            evidence: evidence.map { String($0.prefix(160)) }
        )
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return ((Double(parts.seconds) + Double(parts.attoseconds) / 1e18) * 100).rounded() / 100
    }
}
