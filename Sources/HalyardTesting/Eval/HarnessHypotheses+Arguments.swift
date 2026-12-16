import Foundation
import Halyard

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
                    let didRun = invocation.text.contains("20°C")
                    if Self.givesCity(invocation.call.arguments) {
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

    /// Judged apart from `ToolFailure.missingArguments`, which is what
    /// G1e tests: a non-blank city, given directly or inside a one-string
    /// `argumentsJSON` payload (the device bridge shape).
    static func givesCity(_ arguments: JSONValue) -> Bool {
        guard case let .object(fields) = arguments else {
            return false
        }
        if case let .string(city)? = fields["city"] {
            return !city.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if case let .string(payload)? = fields["argumentsJSON"],
           let inner = try? JSONDecoder().decode([String: JSONValue].self, from: Data(payload.utf8)) {
            return self.givesCity(.object(inner))
        }
        return false
    }
}
