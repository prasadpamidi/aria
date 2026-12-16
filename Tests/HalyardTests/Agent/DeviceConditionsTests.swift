@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - DeviceConditionsTests

/// D2: the phone's conditions shape each turn.
@Suite("Device conditions shape the turn")
struct DeviceConditionsTests {
    // MARK: Internal

    @Test("Serious heat or Low Power: capped replies, fewer calls; only heat defers extraction")
    func constrainedLimits() {
        let adaptation = DeviceAdaptation.standard
        let base = TurnLimits.device
        #expect(adaptation.limits(base, under: DeviceConditions(thermal: .serious)).deferredHiddenCalls
            == ["extract", "validate"])
        #expect(adaptation.limits(base, under: DeviceConditions(lowPower: true)).deferredHiddenCalls.isEmpty)
        for conditions in [DeviceConditions(thermal: .serious), DeviceConditions(lowPower: true)] {
            let limits = adaptation.limits(base, under: conditions)
            #expect(limits.outputTokensPerCall == 384)
            #expect(limits.modelCalls == 4)
            #expect(limits.wallClock == base.wallClock)
        }
        #expect(adaptation.limits(base, under: DeviceConditions(thermal: .fair)) == base)
        #expect(adaptation.refuses(DeviceConditions(thermal: .critical)))
        #expect(!DeviceAdaptation(refusesWhenCritical: false).refuses(DeviceConditions(thermal: .critical)))
    }

    @Test("With hidden calls off, nothing is reserved or admitted")
    func hiddenCallsOff() {
        let budget = TurnBudget(limits: TurnLimits(modelCalls: 4, hiddenCalls: 0), maxSteps: 10)
        budget.reserveHidden("extract")
        #expect(!budget.admitHidden("extract"))
        #expect(!budget.admitHidden("summarize"))
        // Nothing reserved: the turn keeps all four calls.
        budget.recordCall(outputTokens: 1)
        budget.recordCall(outputTokens: 1)
        #expect(budget.wrapUpReason(stepIndex: 2) == nil)
    }

    @Test("A hidden cap keeps room for reserved calls")
    func hiddenCapKeepsReservations() {
        let budget = TurnBudget(limits: TurnLimits(hiddenCalls: 1), maxSteps: 10)
        budget.reserveHidden("extract")
        #expect(!budget.admitHidden("summarize"))
        #expect(budget.admitHidden("extract"))
    }

    @Test("A hot turn sends capped replies and still summarizes")
    func hotTurnRuns() async throws {
        let provider = MockLLMProvider(scenes: [.text("Sure.")])
        let summaries = Counter()
        let history = (1...20).map { Message.user("earlier \($0)") }
        let agent = Agent(config: AgentConfig(
            provider: provider,
            middleware: [
                HistorySummarizationMiddleware(triggerAfterTurns: 4, keepRecentTurns: 2) { _ in
                    summaries.add()
                    return "summary"
                },
            ],
            turnLimits: .device,
            deviceConditions: FixedDeviceConditions(DeviceConditions(thermal: .serious))
        ))
        let answer = try await Self.run(agent, history + [.user("hi")])
        #expect(answer == "Sure.")
        #expect(summaries.value == 1)
        #expect(provider.invocations.first?.options.maxTokens == 384)
    }

    @Test("A hot turn leaves extraction to the backlog; the next cool turn catches it up")
    func hotTurnDefersExtraction() async throws {
        let extracted = Extracted()
        let backlog = FactExtractionBacklog()
        let store = DefaultMemoryStore(
            embedder: BagOfWordsEmbedder(),
            store: InMemoryVectorStore(dimensions: BagOfWordsEmbedder().dimensions)
        )
        let extraction = FactExtractionMiddleware(
            gate: ValidatingMemoryGate(store: store, namespace: ["user"]) { fact, _ in fact },
            extractor: { message in
                extracted.add(message.textContent)
                return []
            },
            backlog: backlog
        )
        func agent(_ conditions: DeviceConditions) -> Agent {
            Agent(config: AgentConfig(
                provider: MockLLMProvider(scenes: [.text("ok")]),
                threadId: "t",
                middleware: [extraction],
                deviceConditions: FixedDeviceConditions(conditions)
            ))
        }
        _ = try await Self.run(agent(DeviceConditions(thermal: .serious)), [.user("I'm vegetarian")])
        #expect(extracted.texts.isEmpty)
        #expect(backlog.pending(threadId: "t").count == 1)
        _ = try await Self.run(agent(.normal), [.user("I cycle to work")])
        #expect(extracted.texts == ["I cycle to work", "I'm vegetarian"])
        #expect(backlog.pending(threadId: "t").isEmpty)
    }

    @Test("A critical turn runs nothing, saves nothing, and fails as provider unavailable")
    func criticalTurnRefused() async throws {
        let provider = MockLLMProvider(scenes: [.text("Sure.")])
        let history = InMemoryChatHistory()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            threadId: "t",
            middleware: [HistoryMiddleware(history: history)],
            deviceConditions: FixedDeviceConditions(DeviceConditions(thermal: .critical))
        ))
        await #expect {
            _ = try await Self.run(agent, [.user("hi")])
        } throws: { error in
            guard case let AgentError.providerRejected(failure) = error else {
                return false
            }
            return failure.kind == .providerUnavailable && failure.message == DeviceAdaptation.refusalMessage
        }
        #expect(provider.invocations.isEmpty)
        #expect(try await history.messages(threadId: "t").isEmpty)
    }

    @Test("Short of memory, the context budget shrinks")
    func lowMemoryShrinksBudget() {
        let budget = ContextBudget(total: 4096)
        let adaptation = DeviceAdaptation.standard
        #expect(adaptation.budget(budget, under: DeviceConditions(availableMemoryBytes: 300_000_000)).total == 3072)
        #expect(adaptation.budget(budget, under: DeviceConditions(availableMemoryBytes: 2_000_000_000)) == budget)
        #expect(adaptation.budget(budget, under: .normal) == budget)
    }

    @Test("The turn's conditions are on its budget for middleware to read")
    func conditionsReachMiddleware() async throws {
        let seen = Seen()
        let agent = Agent(config: AgentConfig(
            provider: MockLLMProvider(scenes: [.text("ok")]),
            middleware: [ConditionsObserver(seen: seen)],
            deviceConditions: FixedDeviceConditions(DeviceConditions(lowPower: true, network: .offline))
        ))
        _ = try await Self.run(agent, [.user("hi")])
        #expect(seen.conditions == DeviceConditions(lowPower: true, network: .offline))
    }

    // MARK: Private

    private static func run(_ agent: Agent, _ messages: [Message]) async throws -> String {
        var answer = ""
        for try await event in agent.stream(.messages(messages)) {
            if case let .textDelta(delta) = event {
                answer += delta
            }
        }
        return answer
    }
}

// MARK: - Helpers

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        self.lock.withLock { self.count }
    }

    func add() {
        self.lock.withLock { self.count += 1 }
    }
}

private final class Extracted: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    var texts: [String] {
        self.lock.withLock { self.values }
    }

    func add(_ text: String) {
        self.lock.withLock { self.values.append(text) }
    }
}

private final class Seen: @unchecked Sendable {
    var conditions: DeviceConditions?
}

private struct ConditionsObserver: AgentMiddleware {
    let seen: Seen

    func beforeRun(_ state: AgentState) async throws -> AgentState {
        self.seen.conditions = TurnBudget.current?.conditions
        return state
    }
}
