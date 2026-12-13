import Aria
import Foundation

// MARK: - Several large results in one turn (S13c)

extension StressFixtures {
    /// Turns that each fetch several large results before answering,
    /// each followed by questions about them.
    ///
    /// One result is digested to the result share; four in one turn are
    /// four digests. On the Mac two digests in one turn plus history
    /// came to 4,832 tokens, and a turn the runaway guard ended after
    /// seven digests left every later request over the window (S13c,
    /// S15b-5).
    public static func severalResultsPerTurn(kilobytes: Int) -> [ConversationScript] {
        let export = "hub__drive_export_sheet"
        let logs = "hub__logs_fetch"
        let turns = [
            ConversationTurn(
                "Export the Q1 and Q2 sales sheets and fetch the checkout and payments logs",
                calls: [
                    ScriptedToolCall(export, arguments: ["sheet": "Q1 sales"]),
                    ScriptedToolCall(export, arguments: ["sheet": "Q2 sales"]),
                    ScriptedToolCall(logs, arguments: ["service": "checkout"]),
                    ScriptedToolCall(logs, arguments: ["service": "payments"]),
                ],
                reply: "Fetched two sheets and two logs."
            ),
            ConversationTurn("What stands out across those, briefly?"),
            ConversationTurn("Any errors in the logs?"),
            ConversationTurn(
                "Now export Q3 and Q4 and fetch the search logs",
                calls: [
                    ScriptedToolCall(export, arguments: ["sheet": "Q3 sales"]),
                    ScriptedToolCall(export, arguments: ["sheet": "Q4 sales"]),
                    ScriptedToolCall(logs, arguments: ["service": "search"]),
                ],
                reply: "Fetched two sheets and one log."
            ),
            ConversationTurn("Compare the four quarters in one line."),
            ConversationTurn("Thanks, that's all."),
        ]
        let script = ConversationScript(
            name: "stress-turn-results-\(kilobytes)kb",
            note: "Two turns that fetch 3–4 results of about \(kilobytes) KB each, then questions about them.",
            tools: Self.largeResultTools(kilobytes: kilobytes),
            turns: turns
        )
        return [script, script.withProviderRunningTools(name: script.name + "-device-shape")]
    }
}
