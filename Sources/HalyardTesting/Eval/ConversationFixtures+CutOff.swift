import Foundation
import Halyard

// MARK: - Replies cut off by the window (D3b)

extension ConversationFixtures {
    /// Turns whose reply runs into the window after the user saw part
    /// of it: a plain turn, a turn after a tool result, and the same in
    /// the shape where the model runs its own tools, as the Mac saw
    /// after a tool call and after the runaway guard's fallback answer.
    public static let cutOffReplies: [ConversationScript] = {
        let turns = [
            ConversationTurn(
                "Tell me about Lisbon's neighbourhoods",
                reply: "Alfama is the oldest, with steep lanes; Baixa is the grid rebuilt after 1755.",
                failsOnCall: 1,
                failure: .overflowAfterText
            ),
            ConversationTurn(
                "What's the weather in Lisbon?",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                reply: "Clear in Lisbon, 20 degrees with a light wind from the north.",
                failsOnCall: 2,
                failure: .overflowAfterText
            ),
            ConversationTurn("Thanks", reply: "You're welcome."),
        ]
        let script = ConversationScript(
            name: "cut-off-replies",
            note: "Replies the window cuts off after part was shown.",
            tools: [Self.weather],
            turns: turns
        )
        let deviceTurns = turns.map { turn in
            ConversationTurn(
                turn.user,
                calls: turn.calls,
                reply: turn.reply,
                failsOnCall: turn.failsOnCall.map { _ in 1 },
                failure: turn.failure
            )
        }
        let device = ConversationScript(name: "cut-off-replies", tools: [Self.weather], turns: deviceTurns)
            .withProviderRunningTools(name: "cut-off-replies-device-shape")
        return [script, device]
    }()
}
