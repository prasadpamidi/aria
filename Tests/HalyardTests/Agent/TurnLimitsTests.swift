@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - TurnLimitsTests

/// D1: a turn spends at most its budget and still answers.
@Suite("Turn limits end a turn with an answer")
struct TurnLimitsTests {
    // MARK: Internal

    @Test("The last step offers no tools, carries the wrap-up note, and the run still says maxStepsReached")
    func lastStepWrapsUp() async throws {
        let calls = (1...5).map { index in
            MockLLMProvider.Scene.toolCall(id: "c\(index)", name: "simplemcp__get_weather", arguments: ["city": "Rome"])
        }
        let provider = MockLLMProvider(scenes: calls + [.text("Sunny.")])
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool],
            systemPrompt: "Be brief.",
            maxSteps: 3
        ))
        let (answer, finish) = try await Self.run(agent)
        #expect(provider.invocations.count == 3)
        #expect(provider.invocations.map(\.tools.isEmpty) == [false, false, true])
        #expect(provider.invocations.last?.messages.first?.textContent.contains(TurnLimits.wrapUpNote) == true)
        #expect(provider.invocations.last?.options.maxTokens == TurnLimits.standard.wrapUpTokens)
        // The scripted wrap-up asked for a tool anyway: not run, so the
        // turn answers with the fallback.
        #expect(answer == TurnLimits.defaultFallbackAnswer)
        #expect(finish == .maxStepsReached)
    }

    @Test("A wrap-up that answers keeps its own text and saves no unanswered call")
    func wrapUpKeepsModelText() async throws {
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "nope", arguments: [:]),
            .toolCall(id: "c2", name: "nope", arguments: [:]),
            .text("I couldn't check that."),
        ])
        let history = InMemoryChatHistory()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool],
            threadId: "t",
            middleware: [HistoryMiddleware(history: history)]
        ))
        let (answer, _) = try await Self.run(agent)
        #expect(answer == "I couldn't check that.")
        let saved = try await history.messages(threadId: "t")
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant, .tool, .assistant])
        #expect(saved.last?.toolCalls.isEmpty == true)
    }

    @Test("A failing real tool is retried at most `repeatedFailures` times")
    func repeatedFailuresWrapUp() async throws {
        let failing = ScriptedTool(
            ToolDefinition(name: "web__fetch", description: "Fetch.", inputSchema: .object(properties: [:], required: [])),
            output: ["text": ""],
            failure: "offline"
        )
        let calls = (1...6).map { MockLLMProvider.Scene.toolCall(id: "c\($0)", name: "web__fetch", arguments: [:]) }
        let provider = MockLLMProvider(scenes: calls + [.text("Offline.")])
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [failing.anyTool],
            turnLimits: TurnLimits(repeatedFailures: 3)
        ))
        _ = try await Self.run(agent)
        #expect(provider.invocations.map(\.tools.isEmpty) == [false, false, false, true])
    }

    @Test("Successful calls never count as a failing streak")
    func successesResetTheStreak() async throws {
        let calls = (1...4).map { index in
            MockLLMProvider.Scene.toolCall(id: "c\(index)", name: "simplemcp__get_weather", arguments: ["city": "Rome"])
        }
        let provider = MockLLMProvider(scenes: calls + [.text("Sunny.")])
        let agent = Agent(config: AgentConfig(provider: provider, tools: [ConversationFixtures.weatherTool]))
        let (answer, finish) = try await Self.run(agent)
        #expect(answer == "Sunny.")
        #expect(finish == .endTurn)
        #expect(provider.invocations.allSatisfy { !$0.tools.isEmpty })
    }

    @Test("Model calls are capped with hidden ones counted, and the last is kept for the answer")
    func modelCallsCountHiddenCalls() async throws {
        let calls = (1...8).map { index in
            MockLLMProvider.Scene.toolCall(id: "c\(index)", name: "simplemcp__get_weather", arguments: ["city": "Rome"])
        }
        let provider = MockLLMProvider(scenes: calls + [.text("Sunny.")])
        let hidden = HiddenCalls()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool],
            middleware: [HiddenCallMiddleware(kind: "summarize", calls: hidden)],
            turnLimits: TurnLimits(modelCalls: 4)
        ))
        _ = try await Self.run(agent)
        // One hidden call, then 3 of the turn's own: two with tools and
        // the wrap-up.
        #expect(hidden.admitted == 1)
        #expect(provider.invocations.map(\.tools.isEmpty) == [false, false, true])
    }

    @Test("A hidden call that would take the answer's call is refused")
    func hiddenCallCannotTakeTheLastCall() {
        let budget = TurnBudget(limits: TurnLimits(modelCalls: 2), maxSteps: 10)
        #expect(budget.admitHidden("summarize"))
        #expect(!budget.admitHidden("extract"))
        budget.recordCall(outputTokens: 10)
        budget.markAnswered()
        #expect(!budget.admitHidden("extract"))
        #expect(budget.refusedHiddenCalls == ["extract": 2])
        #expect(budget.modelCalls == 2)
    }

    @Test("M5: one hidden call before the answer, two in all; the summary keeps its place")
    func hiddenCallsBeforeTheAnswer() {
        let budget = TurnBudget(limits: .device, maxSteps: 10)
        // Extraction reserves its call and its check before the summary
        // asks: the check may not take the summary's place.
        budget.reserveHidden("extract")
        budget.reserveHidden("validate")
        #expect(budget.admitHidden("summarize"))
        #expect(!budget.admitHidden("summarize"))
        budget.recordCall(outputTokens: 10)
        budget.markAnswered()
        #expect(budget.admitHidden("extract"))
        #expect(!budget.admitHidden("validate"))
        #expect(budget.hiddenCalls == ["summarize": 1, "extract": 1])
    }

    @Test("M5: a turn that does not summarize still checks its fact")
    func noSummaryLeavesTheCheck() {
        let budget = TurnBudget(limits: .device, maxSteps: 10)
        budget.reserveHidden("extract")
        budget.reserveHidden("validate")
        budget.recordCall(outputTokens: 10)
        budget.markAnswered()
        #expect(budget.admitHidden("extract"))
        #expect(budget.admitHidden("validate"))
        #expect(!budget.admitHidden("validate"))
    }

    @Test("M5: the check that cannot reserve a hidden slot still ends the turn's own calls as soon")
    func unreservedCheckKeepsStepRoom() {
        let limits = TurnLimits(modelCalls: 5, hiddenCalls: 2, hiddenCallsBeforeAnswer: 1)
        let budget = TurnBudget(limits: limits, maxSteps: 10)
        budget.reserveHidden("extract")
        budget.reserveHidden("validate")
        budget.recordCall(outputTokens: 10)
        budget.recordCall(outputTokens: 10)
        // 2 own calls + extract + check kept = 4: the next is the last.
        #expect(budget.wrapUpReason(stepIndex: 2) == .modelCalls(5))
    }

    @Test("A call reserved for after the answer shortens the turn instead of being refused")
    func reservedCallsKeepRoom() {
        let budget = TurnBudget(limits: TurnLimits(modelCalls: 4), maxSteps: 10)
        budget.reserveHidden("extract")
        budget.recordCall(outputTokens: 10)
        #expect(budget.wrapUpReason(stepIndex: 1) == nil)
        #expect(budget.admitHidden("summarize"))
        // 1 own call, 1 summary, 1 reserved: the next call is the last
        // before the reservation, so it wraps up, and no other hidden
        // call may take its place.
        #expect(budget.wrapUpReason(stepIndex: 2) == .modelCalls(4))
        #expect(!budget.admitHidden("summarize"))
        budget.recordCall(outputTokens: 10)
        budget.markAnswered()
        #expect(budget.admitHidden("extract"))
        #expect(budget.modelCalls == 4)
    }

    @Test("Output tokens cap each call and, once spent, make the next call the wrap-up")
    func outputTokens() {
        let budget = TurnBudget(limits: TurnLimits(outputTokensPerCall: 500, outputTokens: 900), maxSteps: 10)
        #expect(budget.options(GenerationOptions(maxTokens: 2000), wrappingUp: false).maxTokens == 500)
        #expect(budget.options(GenerationOptions(maxTokens: 100), wrappingUp: false).maxTokens == 100)
        budget.recordCall(outputTokens: 500)
        #expect(budget.wrapUpReason(stepIndex: 1) == nil)
        budget.recordCall(outputTokens: 400)
        #expect(budget.wrapUpReason(stepIndex: 2) == .outputTokens(900))
        #expect(budget.options(GenerationOptions(), wrappingUp: true).maxTokens == 256)
    }

    @Test("The wall clock is checked between steps")
    func wallClock() {
        let now = Clock()
        let budget = TurnBudget(limits: TurnLimits(wallClock: .seconds(90)), maxSteps: 10) { now.instant }
        #expect(budget.wrapUpReason(stepIndex: 1) == nil)
        now.advance(.seconds(91))
        #expect(budget.wrapUpReason(stepIndex: 2) == .wallClock(seconds: 90))
        // Once wrapping up, the reason stays.
        #expect(budget.wrapUpReason(stepIndex: 3) == .wallClock(seconds: 90))
    }

    @Test("A validator call refused by the budget is not run and the fact is not saved")
    func validationRefused() async throws {
        let store = DefaultMemoryStore(
            embedder: BagOfWordsEmbedder(),
            store: InMemoryVectorStore(dimensions: BagOfWordsEmbedder().dimensions)
        )
        let ran = HiddenCalls()
        let gate = ValidatingMemoryGate(store: store, namespace: ["user"]) { fact, _ in
            ran.admit()
            return fact
        }
        let budget = TurnBudget(limits: TurnLimits(modelCalls: 1), maxSteps: 10)
        let decision = try await TurnBudget.$current.withValue(budget) {
            try await gate.propose(fact: "user lives in Rome", source: .autoExtracted, metadata: [:])
        }
        #expect(decision == .rejected(reason: ValidatingMemoryGate.outOfBudgetReason))
        #expect(ran.admitted == 0)
    }

    @Test("The turn's limit reaches afterRun")
    func limitReachesAfterRun() async throws {
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "nope", arguments: [:]),
            .toolCall(id: "c2", name: "nope", arguments: [:]),
            .text("Sorry."),
        ])
        let seen = SeenLimit()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool],
            middleware: [LimitObserver(seen: seen)]
        ))
        _ = try await Self.run(agent)
        #expect(seen.reason == .repeatedFailures(toolName: "nope", count: 2))
    }

    // MARK: Private

    private static func run(_ agent: Agent) async throws -> (String, FinishReason?) {
        var answer = ""
        var finish: FinishReason?
        for try await event in agent.stream(.message(.user("weather in Rome?"))) {
            switch event {
            case let .textDelta(delta):
                answer += delta
            case let .finish(reason):
                finish = reason
            default:
                break
            }
        }
        return (answer, finish)
    }
}

// MARK: - Helpers

private final class HiddenCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var admitted: Int {
        self.lock.withLock { self.count }
    }

    func admit() {
        self.lock.withLock { self.count += 1 }
    }
}

/// Makes one hidden call before the first step, as summarization does.
private struct HiddenCallMiddleware: AgentMiddleware {
    let kind: String
    let calls: HiddenCalls

    func beforeRun(_ state: AgentState) async throws -> AgentState {
        if TurnBudget.current?.admitHidden(self.kind) == true {
            self.calls.admit()
        }
        return state
    }
}

private final class SeenLimit: @unchecked Sendable {
    var reason: TurnLimitReason?
}

private struct LimitObserver: AgentMiddleware {
    let seen: SeenLimit

    func afterRun(_ state: AgentState, finalEvent _: AgentEvent) async throws -> AgentState {
        self.seen.reason = state.turnLimit
        return state
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var now = ContinuousClock.now

    var instant: ContinuousClock.Instant {
        self.lock.withLock { self.now }
    }

    func advance(_ duration: Duration) {
        self.lock.withLock { self.now += duration }
    }
}
