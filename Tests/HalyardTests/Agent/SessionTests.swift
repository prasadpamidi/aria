@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - SessionTests

/// H1: a session keeps a conversation's parts across turns, runs one
/// turn at a time, and says what it is waiting on.
@Suite("A session holds one conversation across turns")
struct SessionTests {
    // MARK: Internal

    @Test("Two sends made at once run one after the other")
    func sendsRunInOrder() async throws {
        let model = MockLLMProvider(scenes: [.text("first reply"), .text("second reply")])
        let session = Self.session(provider: SlowProvider(model, delay: .milliseconds(80)))

        let first = Task { try await Self.answer(session.send(.user("first"))) }
        for _ in 0..<200 where await !(session.state().isRunning) {
            try await Task.sleep(for: .milliseconds(1))
        }
        let second = try await Self.answer(session.send(.user("second")))

        #expect(try await [first.value, second] == ["first reply", "second reply"])
        let saved = try await session.parts.history.messages(threadId: "t")
        #expect(saved.map(\.textContent) == ["first", "first reply", "second", "second reply"])
        // The second turn's request saw the whole first turn.
        let lastRequest = try #require(model.invocations.last)
        #expect(lastRequest.messages.map(\.textContent).contains("first reply"))
    }

    @Test("The summary cache is kept across turns (R6)")
    func summaryKeptAcrossTurns() async throws {
        let sessionCalls = try await Self.summarizerCalls(sharedCache: true)
        let freshCalls = try await Self.summarizerCalls(sharedCache: false)
        #expect(sessionCalls < freshCalls)
    }

    @Test("Each turn gets the tools set before it")
    func toolsPerTurn() async throws {
        let model = MockLLMProvider(scenes: [.text("one"), .text("two")])
        let session = Self.session(provider: model)
        _ = try await Self.answer(session.send(.user("a")))
        await session.setTools([Self.echoTool])
        _ = try await Self.answer(session.send(.user("b")))

        #expect(model.invocations.map { $0.tools.map(\.name) } == [[], ["echo"]])
    }

    @Test("State lists calls a killed run left open, and resume writes them back")
    func resumeWritesInterruptedCalls() async throws {
        let ledger = InMemoryToolCallLedger()
        try await ledger.write(ToolCallRecord(
            callId: "c1",
            threadId: "t",
            runId: "r1",
            toolName: "mail__send",
            arguments: .object([:]),
            state: .started
        ))
        let parts = SessionParts(threadId: "t", history: InMemoryChatHistory(), toolCallLedger: ledger)
        let session = Session(
            parts: parts,
            provider: MockLLMProvider(),
            blueprint: .standard(StandardSessionOptions())
        )

        #expect(await session.state().interruptedCalls.map(\.callId) == ["c1"])
        #expect(try await session.resume() == 1)

        let saved = try await parts.history.messages(threadId: "t")
        #expect(saved.flatMap(\.toolCalls).map(\.id) == ["c1"])
        #expect(saved.last?.role == .tool)
        #expect(await session.state().interruptedCalls.isEmpty)
    }

    @Test("State lists approval cards open on the session's thread")
    func statePendingApprovals() async throws {
        let center = ToolApprovalCenter(timeout: .seconds(30))
        let parts = SessionParts(threadId: "t", history: InMemoryChatHistory(), approvals: center)
        let session = Session(parts: parts, provider: MockLLMProvider(), blueprint: .standard(.init()))
        let gate = ToolGate(grants: parts.grants, approver: center.approver)
        let call = ToolCall(id: "c1", name: "files__delete", arguments: .object([:]))
        let asking = Task { await gate.decide(call, effect: .destructive, threadId: "t") }

        var state = await session.state()
        for _ in 0..<200 where state.pendingApprovals.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
            state = await session.state()
        }
        #expect(state.pendingApprovals.map(\.request.call.name) == ["files__delete"])
        await center.answerAll(threadId: "t", with: .deny(reason: nil))
        _ = await asking.value
    }

    @Test("A hot device sends the turn to the server model (A3)")
    func routesOffDeviceWhenHot() async throws {
        let device = MockLLMProvider(scenes: [.text("device")])
        let server = MockLLMProvider(
            scenes: [.text("server")],
            capabilities: ProviderCapabilities(modelIdentifier: "server", maxContextTokens: 32768)
        )
        let parts = SessionParts(threadId: "t", history: InMemoryChatHistory())
        let session = Session(
            parts: parts,
            provider: device,
            deviceConditions: FixedDeviceConditions(DeviceConditions(thermal: .serious)),
            router: ModelRouter(onDevice: device, privateCloud: server, cooldown: parts.cooldown),
            blueprint: .standard(StandardSessionOptions(
                contextBudget: ContextBudget(total: 4096, reservedForOutput: 768)
            ))
        )

        #expect(try await Self.answer(session.send(.user("hi"))) == "server")
        #expect(device.invocations.isEmpty)
        #expect(await session.state().lastRoute == .privateCloud)
    }

    @Test("A send with its own blueprint runs on the session's parts and queue")
    func perSendBlueprint() async throws {
        let chat = MockLLMProvider(scenes: [.text("chat reply")])
        let run = MockLLMProvider(scenes: [.text("run reply")])
        let session = Self.session(provider: SlowProvider(chat, delay: .milliseconds(80)))
        let runBlueprint = SessionBlueprint { turn in
            AgentConfig(
                provider: run,
                systemPrompt: "You are an agent run.",
                threadId: turn.parts.threadId,
                middleware: [HistoryMiddleware(history: turn.parts.history)]
            )
        }

        let chatAnswer = Task { try await Self.answer(session.send(.user("chat"))) }
        // The run is sent while the chat turn is still running.
        for _ in 0..<200 where await !(session.state().isRunning) {
            try await Task.sleep(for: .milliseconds(1))
        }
        let runAnswer = try await Self.answer(session.send(.message(.user("run")), using: runBlueprint))
        #expect(try await [chatAnswer.value, runAnswer] == ["chat reply", "run reply"])

        let saved = try await session.parts.history.messages(threadId: "t")
        #expect(saved.map(\.textContent) == ["chat", "chat reply", "run", "run reply"])
        let runRequest = try #require(run.invocations.first)
        #expect(runRequest.messages.first?.textContent == "You are an agent run.")
        #expect(runRequest.messages.map(\.textContent).contains("chat reply"))
    }

    @Test("A blueprint that leaves the session's thread is refused")
    func refusesOtherThread() async {
        let model = MockLLMProvider(scenes: [.text("never")])
        let session = Session(
            parts: SessionParts(threadId: "t", history: InMemoryChatHistory()),
            provider: model,
            blueprint: SessionBlueprint { turn in AgentConfig(provider: turn.provider, threadId: "other") }
        )
        await #expect(throws: AgentError.self) {
            _ = try await Self.answer(session.send(.user("hi")))
        }
        #expect(model.invocations.isEmpty)
    }

    @Test("The harness hands out one session per thread")
    func harnessSharesSessions() async throws {
        let history = InMemoryChatHistory()
        let harness = Harness { threadId in
            Session(
                parts: SessionParts(threadId: threadId, history: history),
                provider: MockLLMProvider(),
                blueprint: .standard(.init())
            )
        }
        let first = await harness.session(threadId: "a")
        let reference = try JSONDecoder().decode(
            SessionReference.self,
            from: JSONEncoder().encode(first.reference)
        )
        let again = await harness.session(for: reference)
        #expect(first === again)
        #expect(await harness.session(threadId: "b") !== first)
        #expect(await harness.openThreads == ["a", "b"])

        await harness.close(threadId: "a")
        #expect(await harness.session(threadId: "a") !== first)
    }

    @Test("H1d: a capped harness lets the least recently used idle sessions go, never a busy one")
    func harnessLetsIdleSessionsGo() async throws {
        let history = InMemoryChatHistory()
        let slow = SlowProvider(MockLLMProvider(scenes: [.text("done")]), delay: .milliseconds(300))
        let harness = Harness(maxOpenSessions: 2) { threadId in
            Session(
                parts: SessionParts(threadId: threadId, history: history),
                provider: threadId == "busy" ? slow : MockLLMProvider(),
                blueprint: .standard(.init())
            )
        }
        let busy = await harness.session(threadId: "busy")
        let running = Task { try await Self.answer(busy.send(.user("hi"))) }
        for _ in 0..<200 where await !(busy.state().isRunning) {
            try await Task.sleep(for: .milliseconds(1))
        }
        let first = await harness.session(threadId: "a")
        _ = await harness.session(threadId: "b")
        _ = await harness.session(threadId: "c")
        // "busy" is the oldest but runs a turn; "a" and "b" go.
        #expect(await harness.openThreads == ["busy", "c"])
        #expect(await harness.session(threadId: "a") !== first)
        _ = try await running.value
        #expect(await harness.closeIdle() .count == 2)
        #expect(await harness.openThreads.isEmpty)
    }

    // MARK: Private

    private static let echoTool = AnyTool(
        definition: ToolDefinition(name: "echo", description: "Echo the text back.", inputSchema: .object(properties: [:]))
    ) { _, _ in
        .null
    }

    private static func session(provider: any LLMProvider) -> Session {
        Session(
            parts: SessionParts(threadId: "t", history: InMemoryChatHistory()),
            provider: provider,
            blueprint: .standard(StandardSessionOptions())
        )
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

    /// Summarizer calls over eight turns, with the session's cache or a
    /// fresh one per turn as an app that builds an agent per send has.
    private static func summarizerCalls(sharedCache: Bool) async throws -> Int {
        let counter = CallCounter()
        let history = InMemoryChatHistory()
        let model = MockLLMProvider(scenes: (0..<8).map { .text("reply \($0)") })
        let options = StandardSessionOptions(summarization: .init(triggerAfterTurns: 3, keepRecentTurns: 1) { _ in
            counter.increment()
            return "summary"
        })
        let session = Session(
            parts: SessionParts(threadId: "t", history: history),
            provider: model,
            blueprint: sharedCache
                ? .standard(options)
                : SessionBlueprint { turn in
                    let fresh = SessionTurn(
                        parts: SessionParts(threadId: "t", history: history),
                        index: turn.index,
                        provider: turn.provider,
                        tools: turn.tools,
                        conditions: turn.conditions,
                        route: turn.route
                    )
                    return await SessionBlueprint.standard(options).configure(fresh)
                }
        )
        for index in 0..<8 {
            _ = try await Self.answer(session.send(.user("message \(index)")))
        }
        return counter.value
    }
}

// MARK: - SlowProvider

/// Waits before each call, so overlapping sends would interleave.
private struct SlowProvider: LLMProvider {
    // MARK: Lifecycle

    init(_ inner: any LLMProvider, delay: Duration) {
        self.inner = inner
        self.delay = delay
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.inner.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                try? await Task.sleep(for: self.delay)
                do {
                    for try await event in self.inner.stream(messages: messages, tools: tools, options: options) {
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

    private let inner: any LLMProvider
    private let delay: Duration
}

// MARK: - CallCounter

private final class CallCounter: @unchecked Sendable {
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
