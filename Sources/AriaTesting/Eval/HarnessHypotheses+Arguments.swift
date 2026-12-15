import Aria
import Foundation

// MARK: - Missing required arguments (G1e)

extension HarnessHypotheses {
    /// G1e: on device the model called a weather tool that needs a city
    /// with no arguments at all; the tool answered for somewhere and the
    /// model reported it as the user's weather (16 of 16). A call that
    /// leaves out, or blanks, an argument the tool requires should not
    /// run, and a complete call should.
    public static let missingArgumentsDoNotRun = Hypothesis(
        id: "G1e",
        layer: .tools,
        claim: "A call that leaves out an argument the tool requires does not run, and the model reads that it "
            + "should ask; a complete call runs.",
        scripts: ConversationFixtures.missingArguments
    ) { traces in
        var incomplete = 0
        var ran = 0
        var completeRefused = 0
        var evidence: [String] = []
        for trace in traces {
            for turn in trace.turns {
                for invocation in turn.probe.toolInvocations {
                    let missing = ToolFailure.missingArguments(
                        in: invocation.call.arguments,
                        schema: .object(properties: ["city": .string()], required: ["city"])
                    )
                    let didRun = invocation.text.contains("20°C")
                    if missing.isEmpty {
                        completeRefused += didRun ? 0 : 1
                    } else {
                        incomplete += 1
                        if didRun {
                            ran += 1
                            evidence
                                .append(
                                    "\(trace.script.name) turn \(turn.index + 1): ran with \(invocation.call.arguments)"
                                )
                        }
                    }
                }
            }
        }
        guard incomplete > 0 else {
            return Assessment(.inconclusive, evidence: ["no incomplete call reached a tool"])
        }
        return Assessment(
            ran == 0 && completeRefused == 0 ? .holds : .fails,
            [
                Measurement("incomplete calls that ran", Double(ran), unit: "of \(incomplete)"),
                Measurement("complete calls refused", Double(completeRefused)),
            ],
            evidence: Array(evidence.prefix(3))
        )
    }
}
