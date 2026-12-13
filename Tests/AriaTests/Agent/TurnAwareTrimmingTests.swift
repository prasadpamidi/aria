@testable import Aria
import Foundation
import Testing

// MARK: - TurnAwareTrimmingTests

/// S12: history trimming removes whole turns, never a tool call
/// without its result, so a request never carries a result whose call
/// it lacks (FoundationModels refuses it: "Unable to tokenize prompt")
/// and never opens with a reply.
@Suite("Trimming keeps turns and call/result pairs whole")
struct TurnAwareTrimmingTests {
    // MARK: Internal

    // MARK: Grouping

    @Test("Turns start at each user message; systems belong to none")
    func turnsStartAtUser() {
        let messages: [Message] = [
            .assistant("Welcome"),
            .system("instructions"),
            .user("q1"),
            .assistant("", toolCalls: [Self.call("a")]),
            .tool(callId: "a", text: "ra"),
            .assistant("answer 1"),
            .user("q2"),
            .assistant("answer 2"),
        ]
        #expect(ConversationTurns.turns(in: messages) == [[0], [2, 3, 4, 5], [6, 7]])
    }

    @Test("A unit is a call with every result that answers it")
    func unitsPairCallsWithResults() {
        let messages: [Message] = [
            .user("q"),
            .assistant("", toolCalls: [Self.call("a"), Self.call("b")]),
            .tool(callId: "a", text: "ra"),
            .tool(callId: "b", text: "rb"),
            .tool(callId: "stray", text: "rs"),
            .assistant("done"),
        ]
        let turn = ConversationTurns.turns(in: messages)[0]
        #expect(ConversationTurns.units(of: turn, in: messages) == [[0], [1, 2, 3], [4], [5]])
    }

    // MARK: Window

    /// A count cap that lands on a tool result drops that whole turn.
    @Test("The message cap drops whole turns")
    func windowCountDropsWholeTurns() {
        let out = HistoryWindowMiddleware.window(
            messages: [.system("s")] + Self.toolTurn(1) + Self.toolTurn(2) + Self.toolTurn(3),
            maxTurns: 6,
            maxTokens: nil,
            tokenCounter: { _ in 1 }
        )
        #expect(out.map(\.textContent) == ["s", "q3", "", "r3", "answer 3"])
        Self.expectWellFormed(out)
    }

    /// A large result in an older turn takes its whole turn with it.
    @Test("The token cap drops whole turns")
    func windowTokensDropWholeTurns() {
        let big = String(repeating: "x", count: 4000)
        let out = HistoryWindowMiddleware.window(
            messages: Self.toolTurn(1, result: big) + Self.toolTurn(2),
            maxTurns: nil,
            maxTokens: 200,
            tokenCounter: { max(1, $0.textContent.count / 4) }
        )
        #expect(out.map(\.textContent) == ["q2", "", "r2", "answer 2"])
        Self.expectWellFormed(out)
    }

    /// A turn with more steps than the cap keeps its question and its
    /// newest step, and loses whole call/result pieces in between.
    @Test("An oversized newest turn keeps its question and newest step")
    func windowOversizedNewestTurn() {
        var messages: [Message] = [.user("compare")]
        for index in 0..<6 {
            messages.append(.assistant("", toolCalls: [Self.call("c\(index)")]))
            messages.append(.tool(callId: "c\(index)", text: "r\(index)"))
        }
        let out = HistoryWindowMiddleware.window(
            messages: messages,
            maxTurns: 5,
            maxTokens: nil,
            tokenCounter: { _ in 1 }
        )
        #expect(out.map(\.textContent) == ["compare", "", "r4", "", "r5"])
        Self.expectWellFormed(out)
    }

    // MARK: Summarization

    /// Keeping four messages would start at turn 2's result; the kept
    /// part widens to turn 2's question and the summary takes turn 1.
    @Test("Summarization keeps whole turns")
    func summarizationKeepsWholeTurns() async throws {
        let summarized = Summarized()
        let middleware = HistorySummarizationMiddleware(
            triggerAfterTurns: 6,
            keepRecentTurns: 4,
            triggerAfterCharacters: nil
        ) { messages in
            await summarized.record(messages)
            return "summary"
        }
        let state = AgentState(threadId: "t", messages: Self.toolTurn(1) + Self.toolTurn(2) + [.user("q3")])
        let out = try await middleware.beforeStep(state)

        #expect(await summarized.texts == [["q1", "", "r1", "answer 1"]])
        #expect(out.messages.map(\.textContent).dropFirst() == ["q2", "", "r2", "answer 2", "q3"])
        Self.expectWellFormed(out.messages)
    }

    /// When the only turn is the current one there is nothing whole to
    /// summarize, so the history is left alone.
    @Test("Summarization never splits the only turn")
    func summarizationLeavesSingleTurn() async throws {
        var messages: [Message] = [.user("compare")]
        for index in 0..<6 {
            messages.append(.assistant("", toolCalls: [Self.call("c\(index)")]))
            messages.append(.tool(callId: "c\(index)", text: "r\(index)"))
        }
        let middleware = HistorySummarizationMiddleware(triggerAfterTurns: 4, keepRecentTurns: 2) { _ in "summary" }
        let out = try await middleware.beforeStep(AgentState(threadId: "t", messages: messages))
        #expect(out.messages == messages)
    }

    // MARK: Assembler

    @Test("The assembler's history window drops whole turns")
    func assemblerDropsWholeTurns() async {
        let filler = String(repeating: "word ", count: 60)
        var messages: [Message] = []
        for index in 1...6 {
            messages += Self.toolTurn(index, result: filler)
        }
        let assembled = await DefaultContextAssembler().assemble(
            systemPrompt: "System.",
            tools: [],
            state: AgentState(messages: messages),
            budget: ContextBudget(total: 400, reservedForOutput: 0)
        )
        #expect(assembled.allocation.messagesDropped > 0)
        #expect(assembled.allocation.messagesDropped.isMultiple(of: 4), "whole four-message turns")
        Self.expectWellFormed(assembled.messages)
    }

    // MARK: Private

    private actor Summarized {
        private(set) var texts: [[String]] = []

        func record(_ messages: [Message]) {
            self.texts.append(messages.map(\.textContent))
        }
    }

    private static func call(_ id: String) -> ToolCall {
        ToolCall(id: id, name: "lookup", arguments: .object([:]))
    }

    /// Question, call, result, answer.
    private static func toolTurn(_ index: Int, result: String? = nil) -> [Message] {
        [
            .user("q\(index)"),
            .assistant("", toolCalls: [Self.call("c\(index)")]),
            .tool(callId: "c\(index)", text: result ?? "r\(index)"),
            .assistant("answer \(index)"),
        ]
    }

    /// No result without its call, and the conversation opens with
    /// the user.
    private static func expectWellFormed(_ messages: [Message], sourceLocation: SourceLocation = #_sourceLocation) {
        var calls: Set<String> = []
        for message in messages {
            calls.formUnion(message.toolCalls.map(\.id))
            if message.role == .tool {
                #expect(calls.contains(message.toolCallId ?? ""), "orphaned result", sourceLocation: sourceLocation)
            }
        }
        #expect(messages.first { $0.role != .system }?.role == .user, sourceLocation: sourceLocation)
    }
}
