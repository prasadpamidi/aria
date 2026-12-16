import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - HistoryPersistenceMatrixTests

/// R1 across every combination of the middleware that reshape
/// `state.messages`: summarization, the window and recall, each off,
/// at Avyra's settings, or at a setting tight enough to trim the turn's
/// own input out of the prompt.
///
/// The eval's arms cover a few hand-picked stacks; this sweeps the
/// space, so a fix that only works for Avyra's order and numbers shows
/// up here. Every cell must save each script's conversation exactly
/// once, in order, with nothing injected.
@Suite("History persistence matrix")
struct HistoryPersistenceMatrixTests {
    // MARK: Internal

    struct Cell: CustomTestStringConvertible, Sendable {
        let summarization: ReferenceStackConfiguration.Summarization?
        let windowMaxTurns: Int?
        let recall: Bool

        var testDescription: String {
            let summary = self.summarization
                .map { "summarize \($0.triggerAfterTurns)/\($0.keepRecentTurns)" } ?? "no summary"
            let window = self.windowMaxTurns.map { "window \($0)" } ?? "no window"
            return "\(summary), \(window), \(self.recall ? "recall" : "no recall")"
        }

        var configuration: ReferenceStackConfiguration {
            ReferenceStackConfiguration(
                summarization: self.summarization,
                windowMaxTurns: self.windowMaxTurns,
                ragTopK: self.recall ? 4 : nil
            )
        }
    }

    static let cells: [Cell] = {
        let summaries: [ReferenceStackConfiguration.Summarization?] = [
            nil,
            .init(triggerAfterTurns: 8, keepRecentTurns: 4),
            // Keeps nothing verbatim: the turn's own input is folded
            // into the summary before the first step.
            .init(triggerAfterTurns: 2, keepRecentTurns: 0),
        ]
        let windows: [Int?] = [nil, 16, 1]
        return summaries.flatMap { summary in
            windows.flatMap { window in
                [false, true].map { Cell(summarization: summary, windowMaxTurns: window, recall: $0) }
            }
        }
    }()

    static let scripts = [
        ConversationFixtures.longChat,
        ConversationFixtures.toolHeavy,
        ConversationFixtures.recallChat,
    ]

    @Test("Saved history is the conversation, exactly", arguments: Self.cells)
    func historyIsConversation(_ cell: Cell) async {
        for script in Self.scripts {
            let trace = await ConversationRunner.run(script, system: ReferenceStack.system(cell.configuration))
            let history = trace.finalHistory
            #expect(trace.turns.allSatisfy { $0.error == nil }, "\(script.name): a turn errored")
            #expect(history.missing.isEmpty, "\(script.name) lost: \(history.missing.prefix(3))")
            #expect(history.foreign.isEmpty, "\(script.name) saved extra: \(history.foreign.prefix(3))")
            #expect(history.inOrder, "\(script.name): saved out of order")
        }
    }
}
