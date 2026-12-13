import Aria
import AriaTesting
import Foundation
import Testing

// MARK: - StressKnownIssueTests

/// Focused reproductions of what the stress tier found, through the
/// real `Agent` loop with only the middleware that matters.
///
/// Same convention as `KnownIssueRegressionTests`: an open issue is
/// wrapped in `withKnownIssue`, so the suite stays green while it
/// exists and turns red the moment it is fixed. A test that is not
/// wrapped pins the cause, so a fix elsewhere can't hide it.
@Suite("Known issues: scale")
struct StressKnownIssueTests {
    // MARK: S9 — a large result vanishes on the next turn

    /// Avyra's window counts the raw 50 KB result (about 13,000
    /// tokens) against its 4,000-token cap and drops it whole, before
    /// the assembler gets the chance to cut it down to size.
    @Test("S9: the question after a large tool result still sees the result")
    func followUpSeesLargeResult() async throws {
        let request = try await Self.followUpRequest(window: HistoryWindowMiddleware(maxTurns: 16, maxTokens: 4000))
        withKnownIssue("S9: HistoryWindowMiddleware drops a large result whole before the assembler can bound it") {
            #expect(request.contains { $0.role == .tool })
        }
    }

    @Test("S9 cause: without the token window, the assembler keeps the result, cut to size")
    func assemblerAloneKeepsResult() async throws {
        let request = try await Self.followUpRequest(window: nil)
        let result = try #require(request.first { $0.role == .tool })
        let counter = HeuristicTokenCounter()
        #expect(counter.count(text: result.textContent) <= Self.budget.toolResultTokenLimit)
    }

    @Test("S9b: the turn that fetched a large result still sends the user's question with it")
    func resultTurnKeepsQuestion() async throws {
        let history = InMemoryChatHistory()
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: Self.tool.definition.name, arguments: ["service": "checkout"]),
            .text("Fetched."),
        ])
        try await Self.send(
            "Fetch the checkout logs",
            provider: provider,
            history: history,
            window: HistoryWindowMiddleware(maxTurns: 16, maxTokens: 4000)
        )
        let final = try #require(provider.invocations.last?.messages)
        withKnownIssue("S9b: the window keeps only the newest message once one result exceeds maxTokens") {
            #expect(final.contains { $0.role == .user })
        }
    }

    // MARK: S12 — requests that start mid-turn

    /// Suspected cause of "Unable to tokenize prompt" on every turn
    /// from turn 5 of the on-device run: summarization keeps the last
    /// four *messages*, so after four plain turns the kept slice opens
    /// with the assistant's reply, and FoundationModels gets a
    /// transcript whose first entry is a response with no prompt.
    @Test("S12: a summarized request still starts at a user message")
    func summarizedRequestStartsAtUser() async throws {
        let history = InMemoryChatHistory()
        var last: MockLLMProvider?
        for index in 1...5 {
            let provider = MockLLMProvider(scenes: [.text("Reply \(index)")])
            let agent = Agent(config: AgentConfig(
                provider: provider,
                threadId: Self.thread,
                middleware: [
                    HistoryMiddleware(history: history),
                    HistorySummarizationMiddleware(triggerAfterTurns: 8, keepRecentTurns: 4) { _ in "summary" },
                ]
            ))
            for try await _ in agent.stream(.message(.user("Message \(index)"))) { }
            last = provider
        }
        let request = try #require(last?.invocations.last?.messages)
        withKnownIssue("S12: HistorySummarizationMiddleware keeps a slice that can open with a reply") {
            #expect(request.first { $0.role != .system }?.role == .user)
        }
    }

    @Test("S12: a windowed request never carries a tool result without its call")
    func windowKeepsCallWithResult() async throws {
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: Self.tool.definition.name, arguments: ["service": "checkout"]),
            .text("Fetched."),
        ])
        try await Self.send(
            "Fetch the checkout logs",
            provider: provider,
            history: InMemoryChatHistory(),
            window: HistoryWindowMiddleware(maxTurns: 16, maxTokens: 4000)
        )
        let final = try #require(provider.invocations.last?.messages)
        var calls: Set<String> = []
        var orphaned = 0
        for message in final {
            calls.formUnion(message.toolCalls.map(\.id))
            if message.role == .tool, !calls.contains(message.toolCallId ?? "") {
                orphaned += 1
            }
        }
        withKnownIssue("S12: HistoryWindowMiddleware trims message by message, so it can cut a call from its result") {
            #expect(orphaned == 0)
        }
    }

    // MARK: Private

    private static let thread = "stress-known-issue"
    private static let tool = StressFixtures.largeResultTools(kilobytes: 50)[1]
    private static let budget = ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6)

    /// Messages the model receives on the turn after a 50 KB result.
    private static func followUpRequest(window: HistoryWindowMiddleware?) async throws -> [Message] {
        let history = InMemoryChatHistory()
        try await Self.send(
            "Fetch the checkout logs",
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: Self.tool.definition.name, arguments: ["service": "checkout"]),
                .text("Fetched."),
            ]),
            history: history,
            window: window
        )
        let next = MockLLMProvider(scenes: [.text("Mostly 200s.")])
        try await Self.send("What stands out in that?", provider: next, history: history, window: window)
        return try #require(next.invocations.last?.messages)
    }

    private static func send(
        _ text: String,
        provider: MockLLMProvider,
        history: InMemoryChatHistory,
        window: HistoryWindowMiddleware?
    ) async throws {
        var middleware: [any AgentMiddleware] = [HistoryMiddleware(history: history)]
        if let window {
            middleware.append(window)
        }
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [Self.tool.anyTool],
            threadId: Self.thread,
            middleware: middleware,
            contextAssembler: DefaultContextAssembler(),
            contextBudget: Self.budget
        ))
        for try await _ in agent.stream(.message(.user(text))) { }
    }
}
