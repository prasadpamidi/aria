import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - KnownIssueRegressionTests

/// Focused reproductions of bugs the harness eval found, run through
/// the real `Agent` loop rather than by calling a middleware directly.
///
/// Each open bug is wrapped in `withKnownIssue`, so CI stays green
/// while the bug exists and turns red the moment it is fixed: Swift
/// Testing fails a known-issue block that records no issue. When that
/// happens, delete the wrapper and keep the test as a regression guard,
/// as the R1 tests now are.
@Suite("Known issues: middleware composition")
struct KnownIssueRegressionTests {
    // MARK: R1 — history persistence (fixed; kept as regression guards)

    @Test("R1: saved history keeps every turn once the window trims the prompt")
    func historySurvivesWindow() async throws {
        let history = InMemoryChatHistory()
        let turns = (1...8).map { "message \($0)" }
        try await Self.run(turns) {
            [HistoryMiddleware(history: history), HistoryWindowMiddleware(maxTurns: 6)]
        }
        let saved = try await history.messages(threadId: Self.thread).map(\.textContent)
        #expect(saved == Self.transcript(turns))
    }

    @Test("R1: saved history keeps every turn once summarization kicks in")
    func historySurvivesSummarization() async throws {
        let history = InMemoryChatHistory()
        let turns = (1...6).map { "message \($0)" }
        try await Self.run(turns) {
            [
                HistoryMiddleware(history: history),
                HistorySummarizationMiddleware(triggerAfterTurns: 4, keepRecentTurns: 2) { _ in "summary" },
            ]
        }
        let saved = try await history.messages(threadId: Self.thread).map(\.textContent)
        #expect(saved == Self.transcript(turns))
    }

    @Test("R1: recalled memories are not saved into chat history")
    func recallBlockNotSaved() async throws {
        let history = InMemoryChatHistory()
        let memory = DefaultMemoryStore(
            embedder: BagOfWordsEmbedder(),
            store: InMemoryVectorStore(dimensions: 256)
        )
        _ = try await memory.remember(MemoryItem(content: "user is vegetarian"), namespace: ["user"])
        try await Self.run(["plan a vegetarian dinner"]) {
            [
                HistoryMiddleware(history: history),
                RAGMiddleware(memoryStore: memory, namespace: ["user"], instructionPrefix: "## Memories"),
            ]
        }
        let saved = try await history.messages(threadId: Self.thread)
        #expect(!saved.map(\.role).contains(.system))
        #expect(saved.map(\.textContent) == Self.transcript(["plan a vegetarian dinner"]))
    }

    // MARK: R1d — errored turns (fixed; kept as regression guards)

    @Test("R1d: a turn whose model errors before replying still saves the user's message")
    func erroredTurnKeepsUserMessage() async throws {
        let history = InMemoryChatHistory()
        let agent = Agent(config: AgentConfig(
            provider: MockLLMProvider(scenes: []),
            threadId: Self.thread,
            middleware: [HistoryMiddleware(history: history)]
        ))
        do {
            for try await _ in agent.stream(.message(.user("I want to visit Lisbon in May"))) { }
        } catch {}
        let saved = try await history.messages(threadId: Self.thread).map(\.textContent)
        #expect(saved == ["I want to visit Lisbon in May"])
    }

    @Test("R1d: a tool step that finished before the model errored is saved with the message")
    func erroredTurnKeepsFinishedSteps() async throws {
        let history = InMemoryChatHistory()
        let agent = Agent(config: AgentConfig(
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: "simplemcp__get_weather", arguments: ["city": "Lisbon"]),
            ]),
            tools: [ConversationFixtures.weatherTool],
            threadId: Self.thread,
            middleware: [HistoryMiddleware(history: history)]
        ))
        do {
            for try await _ in agent.stream(.message(.user("What's the weather in Lisbon?"))) { }
        } catch {}
        let saved = try await history.messages(threadId: Self.thread)
        #expect(saved.map(\.role) == [.user, .assistant, .tool])
        #expect(saved.first?.textContent == "What's the weather in Lisbon?")
        #expect(saved.last?.toolCallId == "c1")
    }

    @Test("R1d: the turn after an error sees what the user said in it")
    func nextTurnSeesErroredMessage() async throws {
        let history = InMemoryChatHistory()
        let failing = Agent(config: AgentConfig(
            provider: MockLLMProvider(scenes: []),
            threadId: Self.thread,
            middleware: [HistoryMiddleware(history: history)]
        ))
        do {
            for try await _ in failing.stream(.message(.user("I want to visit Lisbon in May"))) { }
        } catch {}
        let provider = MockLLMProvider(scenes: [.text("Lisbon in May it is.")])
        let retry = Agent(config: AgentConfig(
            provider: provider,
            threadId: Self.thread,
            middleware: [HistoryMiddleware(history: history)]
        ))
        for try await _ in retry.stream(.message(.user("Let's try that again"))) { }
        let sent = provider.invocations.first?.messages.map(\.textContent) ?? []
        #expect(sent == ["I want to visit Lisbon in May", "Let's try that again"])
        let saved = try await history.messages(threadId: Self.thread).map(\.textContent)
        #expect(saved == ["I want to visit Lisbon in May", "Let's try that again", "Lisbon in May it is."])
    }

    // MARK: F1 — fact extraction (fixed; kept as regression guards)

    @Test("F1: automatic fact extraction runs on a real turn")
    func extractionRunsInLoop() async throws {
        let probe = ConversationProbe()
        let extractor = probe.counting("extract") { (message: Message) in
            PatternFactExtractor.extract(message.textContent)
        }
        let gate = probe.gate(wrapping: AcceptingGate())
        try await Self.run(["I'm vegetarian, by the way"]) {
            [FactExtractionMiddleware(gate: gate, extractor: extractor)]
        }
        let snapshot = probe.drain()
        #expect(snapshot.auxiliaryCalls["extract"] == 1)
        #expect(snapshot.proposals.map(\.fact) == ["user is vegetarian"])
    }

    @Test("F1: a turn with several tool steps extracts once, from the user's message")
    func extractionOncePerToolTurn() async throws {
        let probe = ConversationProbe()
        let extractor = probe.counting("extract") { (message: Message) in
            PatternFactExtractor.extract(message.textContent)
        }
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "simplemcp__get_weather", arguments: ["city": "Lisbon"]),
            .toolCall(id: "c2", name: "simplemcp__get_weather", arguments: ["city": "Porto"]),
            .text("Both are sunny."),
        ])
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool],
            threadId: Self.thread,
            middleware: [FactExtractionMiddleware(gate: probe.gate(wrapping: AcceptingGate()), extractor: extractor)]
        ))
        for try await _ in agent.stream(.message(.user("I live in Lisbon. Weather here and in Porto?"))) { }
        let snapshot = probe.drain()
        #expect(snapshot.auxiliaryCalls["extract"] == 1)
        #expect(snapshot.proposals.map(\.fact) == ["user lives in lisbon"])
    }

    @Test("F1: extraction reads the turn's message after the window trims it from the prompt")
    func extractionSurvivesWindow() async throws {
        let probe = ConversationProbe()
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "simplemcp__get_weather", arguments: ["city": "Lisbon"]),
            .toolCall(id: "c2", name: "simplemcp__get_weather", arguments: ["city": "Porto"]),
            .text("Both are sunny."),
        ])
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool],
            threadId: Self.thread,
            middleware: [
                // Two messages: by the last step only the newest tool
                // call and its result are left in the list.
                HistoryWindowMiddleware(maxTurns: 2),
                FactExtractionMiddleware(
                    gate: probe.gate(wrapping: AcceptingGate()),
                    extractor: { PatternFactExtractor.extract($0.textContent) },
                    extraMetadata: { _, source in ["sourceText": .string(source.textContent)] }
                ),
            ]
        ))
        let said = "I live in Lisbon. Weather here and in Porto?"
        for try await _ in agent.stream(.message(.user(said))) { }
        let proposals = probe.drain().proposals
        #expect(proposals.map(\.fact) == ["user lives in lisbon"])
        #expect(proposals.first?.metadata["sourceText"] == .string(said))
    }

    // MARK: R2 — unknown tool

    @Test("R2: a call to a tool that doesn't exist does not end the turn")
    func unknownToolIsRecoverable() async throws {
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "weather_lookup", arguments: [:]),
            .text("I couldn't check that."),
        ])
        let history = InMemoryChatHistory()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool],
            threadId: Self.thread,
            middleware: [HistoryMiddleware(history: history)]
        ))
        var answer = ""
        for try await event in agent.stream(.message(.user("weather in Rome?"))) {
            if case let .textDelta(delta) = event {
                answer += delta
            }
        }
        #expect(answer == "I couldn't check that.")
        // The model read which tools are real.
        let result = provider.invocations.last?.messages.last { $0.role == .tool }?.textContent ?? ""
        #expect(result.contains("weather_lookup"))
        #expect(result.contains(ConversationFixtures.weatherTool.name))
        // The turn is saved whole: the bad call is paired with its result.
        let saved = try await history.messages(threadId: Self.thread).map(\.role)
        #expect(saved == [.user, .assistant, .tool, .assistant])
    }

    // MARK: R2b — made-up tool, again and again (fixed in D1)

    @Test("R2b: a model that keeps calling a made-up tool still answers")
    func repeatedUnknownToolStillAnswers() async throws {
        let calls = (1...12).map { MockLLMProvider.Scene.toolCall(id: "c\($0)", name: "weather_lookup", arguments: [:]) }
        let provider = MockLLMProvider(scenes: calls + [.text("I couldn't check that.")])
        let agent = Agent(config: AgentConfig(provider: provider, tools: [ConversationFixtures.weatherTool]))
        var answer = ""
        for try await event in agent.stream(.message(.user("weather in Rome?"))) {
            if case let .textDelta(delta) = event {
                answer += delta
            }
        }
        // The second failed call to the same tool makes the next call
        // the wrap-up (D1): no tools, so the turn answers.
        #expect(!answer.isEmpty)
        #expect(provider.invocations.count == 3)
        #expect(provider.invocations.last?.tools.isEmpty == true)
    }

    // MARK: R6 — summary recomputed every turn

    @Test("R6: agents rebuilt per turn reuse and extend one summary")
    func summaryReusedAcrossTurns() async throws {
        let history = InMemoryChatHistory()
        let cache = HistorySummaryCache()
        let inputs = SummaryInputs()
        let turns = (1...12).map { "message \($0)" }
        try await Self.run(turns) {
            [
                HistoryMiddleware(history: history),
                HistorySummarizationMiddleware(
                    triggerAfterTurns: 8,
                    keepRecentTurns: 4,
                    cache: cache,
                    summarizer: { messages in
                        await inputs.record(messages.count)
                        return "summary"
                    }
                ),
            ]
        }
        // The trigger is first met on turn 5 (9 messages before the
        // reply). Keeping 4 lands mid-turn, so the kept part widens to
        // turn 3's question (S12) and the first summary reads turns 1
        // and 2. From then on, at most every third turn summarizes,
        // and never over the whole history again: an extension reads
        // the summary plus the six messages since it.
        let counts = await inputs.counts
        #expect(counts.count <= 3)
        #expect(counts.first == 4)
        #expect(counts.dropFirst().allSatisfy { $0 <= 7 })
        // Saving is unaffected.
        let saved = try await history.messages(threadId: Self.thread).map(\.textContent)
        #expect(saved == Self.transcript(turns))
    }

    // MARK: Controls

    /// The same loop with nothing reshaping the list saves correctly,
    /// which pins the failures above on middleware composition.
    @Test("Control: history alone saves every turn")
    func historyAloneIsIntact() async throws {
        let history = InMemoryChatHistory()
        let turns = (1...8).map { "message \($0)" }
        try await Self.run(turns) { [HistoryMiddleware(history: history)] }
        let saved = try await history.messages(threadId: Self.thread).map(\.textContent)
        #expect(saved == Self.transcript(turns))
    }

    // MARK: Private

    private static let thread = "known-issues"

    private static func transcript(_ turns: [String]) -> [String] {
        turns.flatMap { [$0, "reply to \($0)"] }
    }

    /// One agent per turn, as Avyra's chat builds them.
    private static func run(
        _ turns: [String],
        middleware: () -> [any AgentMiddleware]
    ) async throws {
        for turn in turns {
            let provider = MockLLMProvider(scenes: [.text("reply to \(turn)")])
            let agent = Agent(config: AgentConfig(
                provider: provider,
                threadId: Self.thread,
                middleware: middleware()
            ))
            for try await _ in agent.stream(.message(.user(turn))) { }
        }
    }
}

// MARK: - SummaryInputs

private actor SummaryInputs {
    private(set) var counts: [Int] = []

    func record(_ count: Int) {
        self.counts.append(count)
    }
}

// MARK: - AcceptingGate

private struct AcceptingGate: MemoryGate {
    func propose(
        fact: String,
        source _: MemorySource,
        metadata _: [String: JSONValue]
    ) async throws -> MemoryGateDecision {
        .accepted(memoryId: UUID().uuidString, normalizedContent: fact)
    }
}
