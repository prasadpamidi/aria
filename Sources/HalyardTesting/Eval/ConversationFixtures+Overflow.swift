import Foundation
import Halyard

// MARK: - Overflow recovery (D3)

extension ConversationFixtures {
    /// Turns whose model call fails once the way a 4K window fails: an
    /// overflow on the step after a tool result, an empty response
    /// there, and both on a turn with no tool. Each script also runs in
    /// the shape where the model runs its own tools, and once with no
    /// tools offered at all, where no runaway guard watches.
    public static let overflowRecovery: [ConversationScript] = {
        let turns = Self.overflowTurns
        let script = ConversationScript(
            name: "overflow-recovery",
            note: "One failing model call a turn: overflow or empty response, after a tool or on a plain turn.",
            tools: [Self.weather],
            turns: turns
        )
        let noTools = ConversationScript(
            name: "overflow-no-tools",
            note: "Plain turns whose request offers no tools fail once.",
            turns: turns.filter(\.calls.isEmpty)
        )
        // On device the model runs its tools in its own call, so the
        // failure comes on call 1, after the tools ran.
        let deviceTurns = turns.map { turn in
            ConversationTurn(
                turn.user,
                calls: turn.calls,
                reply: turn.reply,
                failsOnCall: turn.failsOnCall.map { _ in 1 },
                failure: turn.failure
            )
        }
        let device = ConversationScript(name: "overflow-recovery", tools: [Self.weather], turns: deviceTurns)
            .withProviderRunningTools(name: "overflow-recovery-device-shape")
        return [script, noTools, device]
    }()

    static let overflowTurns = [
        ConversationTurn(
            "What's the weather in Lisbon?",
            calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
            reply: "Clear in Lisbon.",
            failsOnCall: 2
        ),
        ConversationTurn("Thanks, and tomorrow?", reply: "Probably the same."),
        ConversationTurn(
            "And in Porto?",
            calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Porto"])],
            reply: "Clear in Porto too.",
            failsOnCall: 2,
            failure: .emptyResponse
        ),
        ConversationTurn("Summarize my trip plans", reply: "Lisbon then Porto, both clear.", failsOnCall: 1),
        ConversationTurn(
            "Anything else I should pack?",
            reply: "A light jacket.",
            failsOnCall: 1,
            failure: .emptyResponse
        ),
    ]
}
