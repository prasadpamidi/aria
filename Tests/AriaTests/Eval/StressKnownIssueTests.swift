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

    /// Avyra's window used to count the raw 50 KB result (about 13,000
    /// tokens) against its 4,000-token cap and drop it whole, before
    /// the assembler got the chance to cut it down to size. Since
    /// `ToolResultPolicy`, the result enters the conversation as a
    /// digest within its share, so the window has nothing to drop.
    @Test("S9: the question after a large tool result still sees the result")
    func followUpSeesLargeResult() async throws {
        let request = try await Self.followUpRequest(window: HistoryWindowMiddleware(maxTurns: 16, maxTokens: 4000))
        let result = try #require(request.first { $0.role == .tool })
        #expect(result.textContent.hasPrefix("[\(Self.tool.definition.name) returned"))
    }

    /// Pins the cause: with results passed whole, the window drops the
    /// result again, so the fix is the digest and not something else.
    @Test("S9 cause: with results passed whole, the window drops the result")
    func unboundedResultIsDropped() async throws {
        let request = try await Self.followUpRequest(
            window: HistoryWindowMiddleware(maxTurns: 16, maxTokens: 4000),
            policy: .unbounded
        )
        #expect(!request.contains { $0.role == .tool })
    }

    @Test("S9: without the token window, the assembler keeps the result, within its share")
    func assemblerAloneKeepsResult() async throws {
        let request = try await Self.followUpRequest(window: nil)
        let result = try #require(request.first { $0.role == .tool })
        let counter = HeuristicTokenCounter()
        #expect(counter.count(text: result.textContent) <= Self.budget.toolResultTokenLimit)
    }

    // MARK: S8 / S16 — history keeps the digest, the result stays readable

    @Test("S8: saved history keeps the digest, not the 50 KB payload")
    func historySavesDigest() async throws {
        let history = InMemoryChatHistory()
        try await Self.send(
            "Fetch the checkout logs",
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: Self.tool.definition.name, arguments: ["service": "checkout"]),
                .text("Fetched."),
            ]),
            history: history,
            window: nil
        )
        let saved = try await history.messages(threadId: Self.thread)
        let result = try #require(saved.first { $0.role == .tool })
        #expect(result.textContent.utf8.count <= 8 * 1024)
    }

    @Test("S16: a digest's reference reads back the whole result, page by page")
    func digestReferenceReadsWholeResult() async throws {
        let store = InMemoryToolResultStore()
        let reader = ReadToolResultTool(store: store)
        let history = InMemoryChatHistory()
        try await Self.send(
            "Fetch the checkout logs",
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: Self.tool.definition.name, arguments: ["service": "checkout"]),
                .text("Fetched."),
            ]),
            history: history,
            window: nil,
            policy: ToolResultPolicy(budget: Self.budget, store: store),
            extraTools: [AnyTool(reader)]
        )
        let saved = try await history.messages(threadId: Self.thread)
        let digest = try #require(saved.first { $0.role == .tool }?.textContent)
        let range = try #require(digest.range(of: #"result-[0-9a-f]+"#, options: .regularExpression))
        let id = String(digest[range])
        var offset: Int? = 0
        var whole = ""
        while let start = offset {
            let page = try await reader.call(.init(id: id, offset: start), context: ToolContext())
            whole += page.text
            offset = page.nextOffset
        }
        let original = try await Self.tool.anyTool.invoke(["service": "checkout"], ToolContext())
        let text = try #require(String(data: original.canonicalData(), encoding: .utf8))
        #expect(whole == text)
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
        // Held since the S12 fix: the window drops whole turns and
        // never the newest turn's question.
        #expect(final.contains { $0.role == .user })
    }

    // MARK: S12 — a tool result cut from its call

    /// The trigger of "Unable to tokenize prompt" on the Mac: with the
    /// model running its own tools (FoundationModels), Aria saves each
    /// turn as user, reply-with-calls, results. Summarization keeps the
    /// last four messages and the window the last sixteen, so the cut
    /// can land between a call and its result, and the request goes
    /// system → tool → user.
    @Test("S12: with the model running its own tools, summary and window keep each result with its call")
    func deviceShapeKeepsCallWithResult() async {
        // 40 turns: the weather lookup lands on turn 13.
        let script = StressFixtures.longChat(turns: 40).withProviderRunningTools(name: "device-shape")
        let summarized = await Self.orphanedTurns(script, ReferenceStackConfiguration.bare.with {
            $0.summarization = ReferenceStackConfiguration.Summarization(triggerAfterTurns: 8, keepRecentTurns: 4)
        })
        let windowed = await Self.orphanedTurns(script, ReferenceStackConfiguration.bare.with {
            $0.windowMaxTurns = 16
            $0.windowMaxTokens = 4000
        })
        let historyOnly = await Self.orphanedTurns(script, .bare)
        // History alone is clean, as it was on the device.
        #expect(historyOnly.isEmpty)
        #expect(summarized.isEmpty, "turns \(summarized)")
        #expect(windowed.isEmpty, "turns \(windowed)")
    }

    // MARK: S12b — a request that starts with a reply

    /// Not shown to fail on the device by itself (S12 is the trigger
    /// there), but the same count-based cut makes it.
    @Test("S12b: a summarized request still starts at a user message")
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
        #expect(request.first { $0.role != .system }?.role == .user)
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
        #expect(orphaned == 0)
    }

    // MARK: S12c — a turn longer than the window

    /// Revealed by the S12 fix: a turn with more steps than the window
    /// holds keeps its question and newest step but loses whole
    /// call/result pieces from its middle, so the answer misses results
    /// it fetched moments ago.
    @Test("S12c: the step that answers a turn still sees every result that turn fetched")
    func longTurnKeepsItsResults() async throws {
        let script = StressFixtures.longTurn(lookups: 8)
        let trace = await ConversationRunner.run(script, system: ReferenceStack.system(ReferenceStackConfiguration.bare.with {
            $0.windowMaxTurns = 16
        }))
        let turn = try #require(trace.turns.first { !script.turns[$0.index].calls.isEmpty })
        let last = try #require(turn.steps.last)
        // Each kept result still has its call (S12), and the question
        // is still there.
        #expect(last.orphanedToolResults == 0)
        #expect(last.firstConversationRole == .user)
        withKnownIssue("S12c: the window can only cut call/result pieces from the middle of an oversized turn") {
            #expect(last.toolResultCallIds.count == 8)
        }
    }

    // MARK: Private

    /// Turns (1-based) with a request carrying a result but not its call.
    private static func orphanedTurns(
        _ script: ConversationScript,
        _ configuration: ReferenceStackConfiguration
    ) async -> [Int] {
        let trace = await ConversationRunner.run(script, system: ReferenceStack.system(configuration))
        return trace.turns.filter { $0.steps.contains { $0.orphanedToolResults > 0 } }.map { $0.index + 1 }
    }

    private static let thread = "stress-known-issue"
    private static let tool = StressFixtures.largeResultTools(kilobytes: 50)[1]
    private static let budget = ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6)

    /// Messages the model receives on the turn after a 50 KB result.
    private static func followUpRequest(
        window: HistoryWindowMiddleware?,
        policy: ToolResultPolicy? = nil
    ) async throws -> [Message] {
        let history = InMemoryChatHistory()
        try await Self.send(
            "Fetch the checkout logs",
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: Self.tool.definition.name, arguments: ["service": "checkout"]),
                .text("Fetched."),
            ]),
            history: history,
            window: window,
            policy: policy
        )
        let next = MockLLMProvider(scenes: [.text("Mostly 200s.")])
        try await Self.send(
            "What stands out in that?",
            provider: next,
            history: history,
            window: window,
            policy: policy
        )
        return try #require(next.invocations.last?.messages)
    }

    private static func send(
        _ text: String,
        provider: MockLLMProvider,
        history: InMemoryChatHistory,
        window: HistoryWindowMiddleware?,
        policy: ToolResultPolicy? = nil,
        extraTools: [AnyTool] = []
    ) async throws {
        var middleware: [any AgentMiddleware] = [HistoryMiddleware(history: history)]
        if let window {
            middleware.append(window)
        }
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [Self.tool.anyTool] + extraTools,
            threadId: Self.thread,
            middleware: middleware,
            contextAssembler: DefaultContextAssembler(),
            contextBudget: Self.budget,
            toolResultPolicy: policy
        ))
        for try await _ in agent.stream(.message(.user(text))) { }
    }
}
