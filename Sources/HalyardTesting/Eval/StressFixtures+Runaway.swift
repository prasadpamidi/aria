import Foundation
import Halyard

// MARK: - Runaway turns (S15b)

extension StressFixtures {
    /// Turns of the 200-tool chat that run away, at the turns the Mac
    /// lost on one device run (an opener, and a follow-up mid-task),
    /// and a closing chat turn that runs away twice, so the last
    /// resort (no tools) is exercised too.
    public static let runawayTurns: [Int: Int] = [0: 1, 6: 1, 9: 1, 13: 2]

    /// Turns of the device-shape chat that run their tool, then overflow:
    /// a follow-up and an opener.
    public static let runawayAfterToolTurns: Set<Int> = [2, 10]

    /// The 200-tool chat with runaway turns, as Halyard runs tools and as
    /// FoundationModels does.
    public static func runawayChats() -> [ConversationScript] {
        let plain = Self.manyToolsChat(toolCount: 200)
        var turns = plain.turns
        turns.append(ConversationTurn("Thanks, that's everything for now.", reply: "Glad to help."))
        let runaway = turns.enumerated().map { index, turn in
            ConversationTurn(
                turn.user,
                calls: turn.calls,
                reply: turn.reply,
                expect: turn.expect,
                modelFails: turn.modelFails,
                runsAway: Self.runawayTurns[index] ?? 0
            )
        }
        let script = ConversationScript(
            name: "stress-runaway-200",
            note: "200 tools; turns 1, 7 and 10 run away once and turn 14 twice before the model answers.",
            tools: plain.tools,
            turns: runaway
        )
        // The model running its own tools also runs away after them:
        // a follow-up and an opener run their tool, then overflow.
        let afterTools = runaway.enumerated().map { index, turn in
            ConversationTurn(
                turn.user,
                calls: turn.calls,
                reply: turn.reply,
                expect: turn.expect,
                modelFails: turn.modelFails,
                runsAway: turn.runsAway,
                runsAwayAfterTools: Self.runawayAfterToolTurns.contains(index)
            )
        }
        let deviceShape = ConversationScript(
            name: "stress-runaway-200-device-shape",
            note: script.note + " Turns 3 and 11 run their tool, then overflow. The model runs its own tools.",
            tools: plain.tools,
            providerRunsTools: true,
            turns: afterTools
        )
        return [script, deviceShape]
    }
}
