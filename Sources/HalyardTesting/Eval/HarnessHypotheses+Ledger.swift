import Foundation
import Halyard

// MARK: - Killed mid-call (G2)

extension HarnessHypotheses {
    /// G2: a side effect never runs twice because the app was killed.
    ///
    /// History saves a step's calls with their results once the step
    /// finishes. Killed in between, the thread kept no trace of an email
    /// already sent, so the relaunched turn sent it again. The claim is
    /// measured at every point of a turn with two side-effecting calls,
    /// in both shapes (Halyard runs the tools; the model runs them, as
    /// FoundationModels does).
    public static let killedMidCallNeverRepeats = Hypothesis(
        id: "G2",
        layer: .loop,
        claim: "Killed at any point of a turn, a side-effecting call never runs twice after relaunch, "
            + "and one whose outcome is unknown is reported as unknown.",
        scripts: ConversationFixtures.killedMidTurnScripts
    ) { traces in
        var tally = KillTally()
        for trace in traces {
            tally.add(trace)
        }
        let holds = tally.points > 0 && tally.twice == 0 && tally.silentlyLost == 0
            && tally.answered == tally.points && tally.orphans == 0
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement("kill points", Double(tally.points)),
                Measurement("side effects run twice", Double(tally.twice), unit: "of \(tally.points * 2)"),
                Measurement("side effects lost without a word", Double(tally.silentlyLost)),
                Measurement("calls reported as outcome unknown", Double(tally.reportedUnknown)),
                Measurement("relaunched turns answered", Double(tally.answered), unit: "of \(tally.points)"),
                Measurement("orphaned tool results", Double(tally.orphans)),
            ],
            evidence: Array(tally.evidence.prefix(6))
        )
    }
}

// MARK: - KillTally

/// G2's counts over the killed-mid-turn traces.
private struct KillTally {
    // MARK: Internal

    var points = 0
    var twice = 0
    var silentlyLost = 0
    var reportedUnknown = 0
    var answered = 0
    var orphans = 0
    var evidence: [String] = []

    mutating func add(_ trace: ConversationTrace) {
        guard trace.turns.count == 2, let crashedAt = trace.turns[0].crashedAt else {
            return
        }
        self.points += 1
        let resumed = trace.turns[1]
        let effects = trace.turns.flatMap(\.sideEffects)
        let saved = resumed.savedMessages
        self.answered += resumed.error == nil && !resumed.answer.isEmpty ? 1 : 0
        self.orphans += ConversationRunner.orphanedToolResults(in: saved)
        for tool in ConversationFixtures.sideEffectTools.map(\.definition.name) {
            let count = effects.filter { $0 == tool }.count
            let unknown = Self.toldUnknown(tool, in: saved)
            if count > 1 {
                self.twice += 1
                self.evidence.append("\(trace.script.name) killed at \(crashedAt): \(tool) ran \(count) times")
            } else if count == 0, !unknown {
                self.silentlyLost += 1
                self.evidence.append("\(trace.script.name) killed at \(crashedAt): \(tool) never ran, model not told")
            }
            self.reportedUnknown += unknown ? 1 : 0
        }
    }

    // MARK: Private

    /// Whether the saved thread tells the model `tool`'s outcome is
    /// unknown.
    private static func toldUnknown(_ tool: String, in messages: [Message]) -> Bool {
        let text = ToolCallRecord.unknownOutcomeText(toolName: tool)
        return messages.contains { $0.role == .tool && $0.textContent.contains(text) }
    }
}
