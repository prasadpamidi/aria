@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - SessionBackgroundTests

/// H3: a session taken to the background stops its turn at a safe
/// point, keeps everything it had, and finishes the turn on return or
/// after a relaunch, without the user asking again.
@Suite("A session survives going to the background")
struct SessionBackgroundTests {
    // MARK: Internal

    @Test("A stop between tokens keeps the cut reply; wake finishes the turn on the same stream")
    func stopMidReplyThenWake() async throws {
        let model = PacedProvider(MockLLMProvider(scenes: [
            Self.reply(["The plan ", "is to ", "leave at ", "nine."]),
            Self.reply(["The plan is to leave at nine."]),
        ]))
        let (session, parts) = Self.session(provider: model)
        let collector = EventCollector()
        let turn = Task { try await collector.collect(session.send(.user("When do we leave?"))) }
        try await collector.waitForText()

        let report = await session.suspend()
        #expect(report.cutTurn)
        #expect(report.keptCutReply)
        #expect(await session.state().hasCutTurn)
        let calls = model.calls
        try await Task.sleep(for: .milliseconds(60))
        // No model work while away.
        #expect(model.calls == calls)

        await session.wake()
        try await turn.value
        #expect(collector.text.hasSuffix("The plan is to leave at nine."))
        #expect(!collector.sawError)

        let saved = try await parts.history.messages(threadId: "t")
        #expect(saved.map(\.role) == [.user, .assistant, .assistant])
        #expect(saved[1].isInterruptedReply)
        #expect(!saved[2].isInterruptedReply)
        // The finishing request never shows the cut reply to the model.
        let last = try #require(model.inner.invocations.last)
        #expect(!last.messages.contains { $0.textContent.hasPrefix("The plan is") })
        #expect(last.messages.last?.role == .user)
    }

    @Test("A running tool finishes before the stop; the turn stops before the next model call")
    func toolFinishesBeforeStop() async throws {
        let effects = Counter()
        let tool = Self.sendTool(effects: effects, delay: .milliseconds(120))
        let model = PacedProvider(MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "mail__send", arguments: .object([:])),
            Self.reply(["Sent."]),
        ]))
        let (session, parts) = Self.session(provider: model, tools: [tool], ledger: InMemoryToolCallLedger())
        let collector = EventCollector()
        let turn = Task { try await collector.collect(session.send(.user("Send it."))) }
        try await collector.waitForToolStart()

        let report = await session.suspend()
        #expect(report.cutTurn)
        #expect(!report.stoppedMidTool)
        #expect(effects.value == 1)
        #expect(model.inner.invocations.count == 1)

        await session.wake()
        try await turn.value
        #expect(collector.text == "Sent.")
        #expect(effects.value == 1)
        let saved = try await parts.history.messages(threadId: "t")
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant])
    }

    @Test("Sends made while suspended wait for wake")
    func sendsWaitWhileSuspended() async throws {
        let model = MockLLMProvider(scenes: [.text("hello")])
        let (session, _) = Self.session(provider: model)
        let report = await session.suspend()
        #expect(!report.cutTurn)

        let answer = Task { try await Self.answer(session.send(.user("hi"))) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.invocations.isEmpty)
        #expect(await session.state().isSuspended)

        await session.wake()
        #expect(try await answer.value == "hello")
    }

    @Test("Killed while away, a relaunched session finishes the cut turn without a new question")
    func relaunchFinishesCutTurn() async throws {
        let history = InMemoryChatHistory()
        let ledger = InMemoryToolCallLedger()
        let effects = Counter()
        let tool = Self.sendTool(effects: effects, delay: .milliseconds(60))
        let first = PacedProvider(MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "mail__send", arguments: .object([:])),
        ]))
        let (away, _) = Self.session(provider: first, tools: [tool], history: history, ledger: ledger)
        let collector = EventCollector()
        let turn = Task { try? await collector.collect(away.send(.user("Send it."))) }
        try await collector.waitForToolStart()
        _ = await away.suspend()
        // The app is killed: the parked turn and its stream go away.
        turn.cancel()
        _ = await turn.value

        let relaunched = MockLLMProvider(scenes: [Self.reply(["Sent it."])])
        let (session, _) = Self.session(provider: relaunched, tools: [tool], history: history, ledger: ledger)
        #expect(await session.state().awaitsReply)
        #expect(try await Self.answer(session.finishCutTurn()) == "Sent it.")
        #expect(effects.value == 1)
        #expect(await !session.state().awaitsReply)

        // Nothing left to answer: no model call.
        #expect(try await Self.answer(session.finishCutTurn()).isEmpty)
        #expect(relaunched.invocations.count == 1)
        let saved = try await history.messages(threadId: "t")
        #expect(saved.filter { $0.role == .user }.count == 1)
    }

    @Test("A tool that outlasts the tool wait is cut and its outcome reported unknown")
    func toolWaitExpires() async throws {
        let effects = Counter()
        let tool = Self.sendTool(effects: effects, delay: .seconds(5))
        let model = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "mail__send", arguments: .object([:])),
            Self.reply(["I could not confirm it was sent."]),
        ])
        let (session, parts) = Self.session(provider: model, tools: [tool], ledger: InMemoryToolCallLedger())
        let collector = EventCollector()
        let turn = Task { try await collector.collect(session.send(.user("Send it."))) }
        try await collector.waitForToolStart()

        let report = await session.suspend(toolWait: .milliseconds(50))
        #expect(report.cutTurn)
        #expect(report.stoppedMidTool)
        #expect(report.openCalls == 1)

        #expect(await session.wake() == 1)
        try await turn.value
        let saved = try await parts.history.messages(threadId: "t")
        let result = try #require(saved.first { $0.role == .tool })
        #expect(result.textContent.contains(ToolCallRecord.unknownOutcomeText(toolName: "mail__send")))
        #expect(model.invocations.count == 2)
    }

    @Test("A turn that ends within the grace is not cut")
    func graceLetsTurnFinish() async throws {
        let model = PacedProvider(MockLLMProvider(scenes: [Self.reply(["One ", "two ", "three."])]))
        let (session, parts) = Self.session(provider: model)
        let collector = EventCollector()
        let turn = Task { try await collector.collect(session.send(.user("Count."))) }
        try await collector.waitForText()

        let report = await session.suspend(grace: .seconds(2))
        #expect(!report.cutTurn)
        try await turn.value
        #expect(collector.text == "One two three.")
        await session.wake()
        let saved = try await parts.history.messages(threadId: "t")
        #expect(!saved.contains { $0.isInterruptedReply })
    }

    @Test("A stop waits for running tools and holds until it is cleared")
    func turnStopCountsTools() throws {
        let stop = TurnStop()
        #expect(!stop.shouldStop)
        stop.toolStarted()
        stop.request()
        #expect(!stop.shouldStop)
        stop.toolEnded()
        #expect(stop.shouldStop)
        #expect(throws: CancellationError.self) { try stop.checkpoint() }
        stop.clear()
        #expect(!stop.shouldStop)
    }

    // MARK: Private

    private static func reply(_ chunks: [String]) -> MockLLMProvider.Scene {
        MockLLMProvider.Scene(
            [.messageStart(messageId: UUID().uuidString)] + chunks.map { .textDelta($0) } + [.messageStop(.endTurn)]
        )
    }

    private static func sendTool(effects: Counter, delay: Duration) -> AnyTool {
        AnyTool(definition: ToolDefinition(
            name: "mail__send",
            description: "Send an email.",
            inputSchema: .object(properties: [:])
        )) { _, _ in
            try await Task.sleep(for: delay)
            effects.increment()
            return .object(["sent": .bool(true)])
        }
    }

    private static func session(
        provider: any LLMProvider,
        tools: [AnyTool] = [],
        history: InMemoryChatHistory = InMemoryChatHistory(),
        ledger: InMemoryToolCallLedger? = nil
    ) -> (Session, SessionParts) {
        let parts = SessionParts(threadId: "t", history: history, toolCallLedger: ledger)
        let session = Session(
            parts: parts,
            provider: provider,
            tools: tools,
            blueprint: .standard(StandardSessionOptions())
        )
        return (session, parts)
    }

    private static func answer(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async throws -> String {
        var text = ""
        for try await event in stream {
            if case let .textDelta(delta) = event {
                text += delta
            }
        }
        return text
    }
}

// MARK: - PacedProvider

/// Waits between events, as a model generating token by token does, and
/// counts the events it produced.
private final class PacedProvider: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ inner: MockLLMProvider, pace: Duration = .milliseconds(15)) {
        self.inner = inner
        self.pace = pace
    }

    // MARK: Internal

    let inner: MockLLMProvider

    var capabilities: ProviderCapabilities {
        self.inner.capabilities
    }

    var calls: Int {
        self.lock.withLock { self.produced }
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let inner = self.inner.stream(messages: messages, tools: tools, options: options)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in inner {
                        try await Task.sleep(for: self.pace)
                        self.lock.withLock { self.produced += 1 }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private let pace: Duration
    private let lock = NSLock()
    private var produced = 0
}

// MARK: - EventCollector

/// Collects a turn's events and lets a test wait for one.
private final class EventCollector: @unchecked Sendable {
    // MARK: Internal

    var text: String {
        self.lock.withLock { self.collected }
    }

    var sawError: Bool {
        self.lock.withLock { self.errored }
    }

    func collect(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async throws {
        for try await event in stream {
            self.lock.withLock {
                switch event {
                case let .textDelta(delta):
                    self.collected += delta
                case .toolExecutionStart:
                    self.toolStarted = true
                case .error:
                    self.errored = true
                default:
                    break
                }
            }
        }
    }

    func waitForText() async throws {
        for _ in 0..<400 where self.text.isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func waitForToolStart() async throws {
        for _ in 0..<400 where !self.lock.withLock({ self.toolStarted }) {
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: Private

    private let lock = NSLock()
    private var collected = ""
    private var errored = false
    private var toolStarted = false
}

// MARK: - Counter

private final class Counter: @unchecked Sendable {
    // MARK: Internal

    var value: Int {
        self.lock.withLock { self.count }
    }

    func increment() {
        self.lock.withLock { self.count += 1 }
    }

    // MARK: Private

    private let lock = NSLock()
    private var count = 0
}
