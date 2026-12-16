import Foundation
import Halyard

// MARK: - Server model outages (A2)

extension ConversationFixtures {
    /// Turns whose server model (Private Cloud Compute) can't serve a
    /// call: out of quota before any tool, offline after a tool result,
    /// rate limited and down on plain turns. The same turns run in the
    /// shape where the model runs its own tools, where the failure comes
    /// after the tools took effect.
    public static let cloudOutages: [ConversationScript] = {
        let turns = Self.cloudOutageTurns
        let script = ConversationScript(
            name: "cloud-outages",
            note: "The server model can't serve one call a turn: quota, network, rate limit, outage.",
            tools: [Self.weather],
            turns: turns
        )
        // On device the server model runs its tools in its own call,
        // so the failure comes on call 1, after the tools ran.
        let deviceTurns = turns.map { turn in
            ConversationTurn(
                turn.user,
                calls: turn.calls,
                reply: turn.reply,
                failsOnCall: turn.failsOnCall.map { _ in 1 },
                failure: turn.failure
            )
        }
        let device = ConversationScript(name: "cloud-outages", tools: [Self.weather], turns: deviceTurns)
            .withProviderRunningTools(name: "cloud-outages-device-shape")
        return [script, device]
    }()

    static let cloudOutageTurns = [
        ConversationTurn(
            "What's the weather in Lisbon?",
            calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
            reply: "Clear in Lisbon.",
            failsOnCall: 1,
            failure: .quotaReached
        ),
        ConversationTurn(
            "And in Porto?",
            calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Porto"])],
            reply: "Clear in Porto too.",
            failsOnCall: 2,
            failure: .networkFailure
        ),
        ConversationTurn("Any packing tips?", reply: "A light jacket.", failsOnCall: 1, failure: .rateLimited),
        ConversationTurn(
            "Summarize the trip",
            reply: "Lisbon then Porto, both clear.",
            failsOnCall: 1,
            failure: .serviceUnavailable
        ),
        ConversationTurn("Thanks", reply: "You're welcome."),
    ]
}
