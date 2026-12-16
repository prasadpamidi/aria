import Foundation
import Halyard

// MARK: - Tool gate (G3)

extension HarnessHypotheses {
    /// G3: nothing that changes the world runs without a decision.
    public static let gateDecidesEverySideEffect = Hypothesis(
        id: "G3",
        layer: .loop,
        claim: "Every call to a tool that is not read-only is decided (rule, grant or user) before it runs, "
            + "and read-only calls never ask.",
        scripts: ConversationFixtures.gatedTools
    ) { traces in
        var gated = 0
        var decided = 0
        var readOnlyAsks = 0
        for trace in traces {
            let readOnly = Self.readOnlyTools(in: trace.script)
            for turn in trace.turns {
                let calls = trace.script.turns[turn.index].calls.filter { !readOnly.contains($0.name) }
                gated += calls.count
                decided += turn.probe.toolInvocations.filter { invocation in
                    !readOnly.contains(invocation.call.name) && invocation.decision != nil
                }.count
                readOnlyAsks += turn.probe.approvalAsks.filter(readOnly.contains).count
            }
        }
        return Assessment(
            gated > 0 && decided == gated && readOnlyAsks == 0 ? .holds : .fails,
            [
                Measurement("calls that change things, decided", Double(decided), unit: "of \(gated)"),
                Measurement("read-only calls that asked", Double(readOnlyAsks)),
            ]
        )
    }

    /// G3b: a denied call is the model's to explain, not the turn's end.
    public static let deniedCallStillAnswers = Hypothesis(
        id: "G3b",
        layer: .loop,
        claim: "A denied call does not run, reaches the model as a result, and the turn still answers.",
        scripts: ConversationFixtures.gatedTools
    ) { traces in
        var denied = 0
        var answered = 0
        var ran = 0
        for trace in traces {
            for turn in trace.turns {
                let refusals = turn.probe.toolInvocations.filter { $0.decision?.allowed == false }
                guard !refusals.isEmpty else {
                    continue
                }
                denied += refusals.count
                ran += refusals.filter(\.ran).count
                answered += turn.error == nil && !turn.answer.isEmpty ? refusals.count : 0
            }
        }
        guard denied > 0 else {
            return Assessment(.inconclusive, evidence: ["no call was denied: there is no gate"])
        }
        return Assessment(
            answered == denied && ran == 0 ? .holds : .fails,
            [
                Measurement("denied calls", Double(denied)),
                Measurement("turns with a denial that answered", Double(answered), unit: "of \(denied)"),
                Measurement("denied calls that ran", Double(ran)),
            ]
        )
    }

    /// G3c: a grant belongs to the conversation, not to one agent.
    public static let grantOutlivesAgent = Hypothesis(
        id: "G3c",
        layer: .loop,
        claim: "A tool allowed for the conversation is not asked about again, though each send builds a new agent.",
        scripts: ConversationFixtures.gatedTools
    ) { traces in
        var granted = 0
        var askedAgain = 0
        for trace in traces where trace.turns.count > 4 {
            guard trace.turns[1].probe.approvalAsks.contains("calendar__create_event") else {
                continue
            }
            granted += 1
            askedAgain += trace.turns[4].probe.approvalAsks.filter { $0 == "calendar__create_event" }.count
        }
        guard granted > 0 else {
            return Assessment(.inconclusive, evidence: ["no grant was given: there is no gate"])
        }
        return Assessment(
            askedAgain == 0 ? .holds : .fails,
            [
                Measurement("grants given", Double(granted)),
                Measurement("asked again after a grant", Double(askedAgain)),
            ]
        )
    }

    /// G3d: deciding costs no generation. Hidden calls (summary,
    /// extraction, validation) are M5's to count; this counts the
    /// turn's own model calls against the script.
    public static let gateAddsNoModelCalls = Hypothesis(
        id: "G3d",
        layer: .cost,
        claim: "The gate adds no model calls: each turn makes exactly the calls its script plays.",
        scripts: ConversationFixtures.gatedTools
    ) { traces in
        var turns = 0
        var extra = 0
        for trace in traces {
            for turn in trace.turns {
                turns += 1
                let expected = trace.script.providerRunsTools ? 1 : trace.script.turns[turn.index].calls.count + 1
                extra += max(0, turn.steps.count - expected)
            }
        }
        return Assessment(
            extra == 0 ? .holds : .fails,
            [Measurement("model calls beyond the script", Double(extra), unit: "over \(turns) turns")]
        )
    }

    private static func readOnlyTools(in script: ConversationScript) -> Set<String> {
        Set(script.tools.filter { $0.definition.effect == .readOnly }.map(\.definition.name))
    }
}
