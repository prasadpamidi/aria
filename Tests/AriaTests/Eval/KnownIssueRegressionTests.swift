import Aria
import AriaTesting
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

    // MARK: R1d — errored turns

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
        withKnownIssue("R1d: the input is saved by the first afterStep, which never runs when the first step throws") {
            #expect(saved == ["I want to visit Lisbon in May"])
        }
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
        let agent = Agent(config: AgentConfig(provider: provider, tools: [ConversationFixtures.weatherTool]))
        var failed = false
        do {
            for try await _ in agent.stream(.message(.user("weather in Rome?"))) { }
        } catch {
            failed = true
        }
        withKnownIssue("R2: AgentToolExecution throws toolNotFound, which ends the run") {
            #expect(!failed)
        }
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
