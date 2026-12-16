import Foundation
import Halyard

// MARK: - S15b: runaway turns still answer

extension StressHypotheses {
    /// S15b: a turn whose model call runs away (no text, then
    /// `contextWindowExceeded`, with or without having run its tool)
    /// still gets its answer, and its tool exactly once.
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
            claim: "A turn whose model call runs away, before showing anything or after running its tool, "
                + "still gets its answer, and its tool exactly once.",
            scripts: scripts
        ) { traces in
            let figures = RunawayFigures(traces)
            let runaways = figures.runaways
            let answered = figures.answered
            let toolTurns = figures.toolTurns
            let toolCalled = figures.toolCalled
            let evidence = figures.evidence
            guard runaways > 0 else {
                return Assessment(.inconclusive)
            }
            return Assessment(
                answered == runaways && toolCalled == toolTurns ? .holds : .fails,
                [
                    Measurement("runaway turns answered", Double(answered), unit: "of \(runaways)"),
                    Measurement("tool called once", Double(toolCalled), unit: "of \(toolTurns)"),
                ],
                evidence: Array(evidence.prefix(4))
            )
        }
    }
}

// MARK: - RunawayFigures

/// What S15b counts across a set of traces.
private struct RunawayFigures {
    // MARK: Lifecycle

    init(_ traces: [ConversationTrace]) {
        for trace in traces {
            for turn in trace.turns {
                self.count(turn, scripted: trace.script.turns[turn.index], script: trace.script.name)
            }
        }
    }

    // MARK: Internal

    var runaways = 0
    var answered = 0
    var toolTurns = 0
    var toolCalled = 0
    var evidence: [String] = []

    // MARK: Private

    private mutating func count(_ turn: TurnTrace, scripted: ConversationTurn, script: String) {
        guard scripted.runsAway > 0 || scripted.runsAwayAfterTools else {
            return
        }
        self.runaways += 1
        let ok = turn.error == nil && !turn.answer.isEmpty
        self.answered += ok ? 1 : 0
        if !ok {
            self.evidence.append("\(script), turn \(turn.index + 1): \(turn.error ?? "no answer")")
        }
        guard let tool = scripted.calls.first?.name else {
            return
        }
        self.toolTurns += 1
        // Exactly once: a tool that ran is never run again.
        let calls = turn.toolsCalled.filter { $0 == tool }.count
        self.toolCalled += calls == 1 ? 1 : 0
        if calls != 1 {
            self.evidence.append("\(script), turn \(turn.index + 1): \(tool) called \(calls) times")
        }
    }
}
