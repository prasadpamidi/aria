@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - ToolCallLedgerTests

/// G2: every tool call is journaled before it runs, a run that ended
/// mid-call is written back into the conversation, and a repeat of an
/// interrupted call is answered from the ledger instead of running.
@Suite("Tool calls are journaled before they run")
struct ToolCallLedgerTests {
    // MARK: Internal

    @Test("The pipeline writes pending, started, then finished with what the model read")
    func pipelineJournalsEachStage() async {
        let ledger = RecordingLedger()
        let pipeline = ToolInvocationPipeline(scope: Self.scope(ledger, run: "r1"))
        let invocation = await pipeline.invoke(Self.send) { .text("sent") }

        #expect(await ledger.states == [.pending, .started, .finished])
        #expect(invocation.text == "sent")
        let open = await ledger.open(threadId: "t")
        #expect(open.first?.resultText == "sent")
        #expect(open.first?.runId == "r1")
    }

    @Test("A call whose record cannot be written is not run")
    func unrecordedCallDoesNotRun() async {
        let ledger = RecordingLedger(failWrites: true)
        let ran = Flag()
        let invocation = await ToolInvocationPipeline(scope: Self.scope(ledger, run: "r1")).invoke(Self.send) {
            ran.set()
            return .text("sent")
        }

        #expect(!ran.value)
        #expect(invocation.result.isError)
        #expect(invocation.text == ToolInvocationPipeline.notRecordedText)
    }

    @Test("A call cancelled mid-run stays started: its outcome is unknown")
    func cancelledCallStaysStarted() async {
        let ledger = RecordingLedger()
        let pipeline = ToolInvocationPipeline(scope: Self.scope(ledger, run: "r1"))
        let task = Task {
            await pipeline.invoke(Self.send) {
                try await Task.sleep(for: .seconds(5))
                return .text("sent")
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        _ = await task.value

        #expect(await ledger.states == [.pending, .started])
    }

    @Test("A repeat of a finished call from an earlier run gets its result without running")
    func repeatOfFinishedCallIsAnswered() async {
        let ledger = InMemoryToolCallLedger()
        await ledger.write(Self.record(.finished, run: "r0", result: "sent at 9:01"))
        let ran = Flag()
        let invocation = await ToolInvocationPipeline(scope: Self.scope(ledger, run: "r1")).invoke(Self.send) {
            ran.set()
            return .text("sent again")
        }

        #expect(!ran.value)
        #expect(invocation.text == "sent at 9:01")
    }

    @Test("A repeat of a call left running is reported as unknown, not run")
    func repeatOfStartedCallIsUnknown() async {
        let ledger = InMemoryToolCallLedger()
        await ledger.write(Self.record(.started, run: "r0"))
        let ran = Flag()
        let invocation = await ToolInvocationPipeline(scope: Self.scope(ledger, run: "r1")).invoke(Self.send) {
            ran.set()
            return .text("sent again")
        }

        #expect(!ran.value)
        #expect(invocation.result.isError)
        #expect(invocation.text == ToolCallRecord.unknownOutcomeText(toolName: "send_email"))
    }

    @Test("A call that never started may run; other arguments are a different call")
    func pendingOrDifferentCallsRun() async {
        let ledger = InMemoryToolCallLedger()
        await ledger.write(Self.record(.pending, run: "r0"))
        await ledger.write(ToolCallRecord(
            callId: "c9",
            threadId: "t",
            runId: "r0",
            toolName: "send_email",
            arguments: ["to": "bo@example.com"],
            state: .started
        ))
        let ran = Counter()
        let pipeline = ToolInvocationPipeline(scope: Self.scope(ledger, run: "r1"))
        _ = await pipeline.invoke(Self.send) {
            ran.increment()
            return .text("sent")
        }

        #expect(ran.value == 1)
    }

    @Test("History writes interrupted calls back before loading, once")
    func historyRestoresInterruptedCalls() async throws {
        let ledger = InMemoryToolCallLedger()
        let history = InMemoryChatHistory()
        try await history.append(.user("Email Ana"), threadId: "t")
        await ledger.write(Self.record(.finished, run: "r0", result: "sent"))
        await ledger.write(ToolCallRecord(
            callId: "c2",
            threadId: "t",
            runId: "r0",
            toolName: "create_event",
            arguments: ["time": "15:00"],
            state: .started
        ))
        let middleware = HistoryMiddleware(history: history, toolCallLedger: ledger)

        let state = try await middleware.beforeRun(AgentState(threadId: "t", messages: [.user("Try again")]))
        _ = try await HistoryMiddleware(history: history, toolCallLedger: ledger)
            .beforeRun(AgentState(threadId: "t", messages: []))

        let saved = try await history.messages(threadId: "t")
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .tool, .user])
        #expect(saved[1].toolCalls.map(\.id) == ["c1", "c2"])
        #expect(saved[2].textContent == "sent")
        #expect(saved[3].textContent == ToolCallRecord.unknownOutcomeText(toolName: "create_event"))
        #expect(state.messages.count == 5)
        #expect(await ledger.open(threadId: "t").allSatisfy(\.repaired))
    }

    @Test("History skips an interrupted call the thread already holds")
    func historySkipsSavedCalls() async throws {
        let ledger = InMemoryToolCallLedger()
        let history = InMemoryChatHistory()
        try await history.appendAll(
            [
                .user("Email Ana"),
                .assistant("", toolCalls: [ToolCall(id: "fm-1", name: "send_email", arguments: Self.send.arguments)]),
                .tool(callId: "fm-1", text: "sent"),
            ],
            threadId: "t"
        )
        await ledger.write(Self.record(.finished, run: "r0", result: "sent"))

        _ = try await HistoryMiddleware(history: history, toolCallLedger: ledger)
            .beforeRun(AgentState(threadId: "t", messages: []))

        #expect(try await history.messages(threadId: "t").count == 3)
    }

    @Test("An agent run journals its calls and closes them once the step is saved")
    func agentClosesSavedSteps() async throws {
        let ledger = RecordingLedger()
        let history = InMemoryChatHistory()
        let agent = Self.agent(
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: "send_email", arguments: Self.send.arguments),
                .text("Sent."),
            ]),
            history: history,
            ledger: ledger,
            effects: Counter()
        )
        for try await _ in agent.stream(.message(.user("Email Ana"))) {}

        #expect(await ledger.states == [.pending, .started, .finished])
        #expect(await ledger.open(threadId: "t").isEmpty)
    }

    @Test("Killed mid-call, the relaunched run never sends twice")
    func relaunchAfterKillDoesNotRepeat() async throws {
        let ledger = InMemoryToolCallLedger()
        let history = InMemoryChatHistory()
        let effects = Counter()
        // First run: the tool sends, then hangs; the app dies.
        let first = Self.agent(
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: "send_email", arguments: Self.send.arguments),
                .text("Sent."),
            ]),
            history: history,
            ledger: ledger,
            effects: effects,
            hangsAfterEffect: true
        )
        let task = Task {
            for try await _ in first.stream(.message(.user("Email Ana"))) {}
        }
        // Killed once the email has gone out.
        while effects.value == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        _ = try? await task.value

        // Relaunch: a model that lost the turn asks again.
        let relaunched = Self.agent(
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c2", name: "send_email", arguments: Self.send.arguments),
                .text("I couldn't confirm it."),
            ]),
            history: history,
            ledger: ledger,
            effects: effects
        )
        for try await _ in relaunched.stream(.message(.user("Email Ana"))) {}

        #expect(effects.value == 1)
        let saved = try await history.messages(threadId: "t")
        let unknown = ToolCallRecord.unknownOutcomeText(toolName: "send_email")
        #expect(saved.filter { $0.role == .tool && $0.textContent == unknown }.count == 2)
        #expect(await ledger.open(threadId: "t").isEmpty)
    }

    // MARK: Private

    private actor RecordingLedger: ToolCallLedger {
        // MARK: Lifecycle

        init(failWrites: Bool = false) {
            self.failWrites = failWrites
        }

        // MARK: Internal

        var states: [ToolCallState] = []

        func write(_ record: ToolCallRecord) async throws {
            if self.failWrites {
                throw CancellationError()
            }
            self.states.append(record.state)
            await self.base.write(record)
        }

        func open(threadId: String) async -> [ToolCallRecord] {
            await self.base.open(threadId: threadId)
        }

        func close(threadId: String, runId: String?) async {
            await self.base.close(threadId: threadId, runId: runId)
        }

        // MARK: Private

        private let failWrites: Bool
        private let base = InMemoryToolCallLedger()
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false

        var value: Bool {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.isSet
        }

        func set() {
            self.lock.lock()
            self.isSet = true
            self.lock.unlock()
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.count
        }

        func increment() {
            self.lock.lock()
            self.count += 1
            self.lock.unlock()
        }
    }

    private static let send = ToolCall(id: "c1", name: "send_email", arguments: ["to": "ana@example.com"])

    private static func scope(_ ledger: any ToolCallLedger, run: String) -> ToolCallScope {
        ToolCallScope(threadId: "t", runId: run, ledger: ledger)
    }

    private static func record(_ state: ToolCallState, run: String, result: String? = nil) -> ToolCallRecord {
        ToolCallRecord(
            callId: "c1",
            threadId: "t",
            runId: run,
            toolName: "send_email",
            arguments: Self.send.arguments,
            state: state,
            resultText: result
        )
    }

    private static func agent(
        provider: MockLLMProvider,
        history: any ChatHistory,
        ledger: any ToolCallLedger,
        effects: Counter,
        hangsAfterEffect: Bool = false
    ) -> Agent {
        let tool = AnyTool(definition: ToolDefinition(
            name: "send_email",
            description: "Send an email.",
            inputSchema: .object(properties: ["to": .string(description: "Recipient")], required: ["to"])
        )) { _, _ in
            effects.increment()
            if hangsAfterEffect {
                try await Task.sleep(for: .seconds(30))
            }
            return ["sent": true]
        }
        return Agent(config: AgentConfig(
            provider: provider,
            tools: [tool],
            threadId: "t",
            middleware: [HistoryMiddleware(history: history, toolCallLedger: ledger)],
            toolCallLedger: ledger
        ))
    }
}
