#if canImport(FoundationModels)
    @testable import AgentKit
    import Halyard
    import HalyardTesting
    import Foundation
    import Testing
    import WorkflowKit

    // MARK: - AgentRuntimeSessionTests

    /// H1b: agent runs go through their thread's `Session`, so two runs
    /// on one thread queue instead of interleaving their history, and a
    /// run journals to the session's ledger.
    @Suite("Agent runs share their thread's session")
    @MainActor
    struct AgentRuntimeSessionTests {
        @Test("Two runs on one thread run one after the other on one session")
        @available(iOS 26.0, macOS 26.0, *)
        func runsShareTheThreadSession() async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("agentkit-session-\(UUID().uuidString)")
            let store = try AgentStore(directory: directory.appendingPathComponent("agents"))
            let runStore = try AgentRunStore(directory: directory.appendingPathComponent("runs"))
            let history = InMemoryChatHistory()
            let ledger = InMemoryToolCallLedger()
            let model = MockLLMProvider(scenes: [.text("first done"), .text("second done")])
            let slow = DelayedProvider(model, delay: .milliseconds(80))
            AgentRuntime.boot(
                store: store,
                runStore: runStore,
                chatHistory: history,
                checkpointer: InMemoryCheckpointer(),
                broker: CapabilityBroker(),
                skillProvider: nil,
                extraTools: { _ in [] },
                sessionParts: { threadId in
                    SessionParts(threadId: threadId, history: history, toolCallLedger: ledger)
                },
                makeProvider: { _, _, _ in slow }
            )
            let runtime = try #require(AgentRuntime.shared)
            let agent = AgentDefinition(name: "Planner", systemPrompt: "Plan the day.")
            try store.save(agent)

            let first = Task { try await Self.output(runtime.runStreaming(
                agentID: agent.id, input: "first", attended: true, threadId: "thread-1"
            )) }
            for _ in 0..<500 where await !(runtime.harness.session(threadId: "thread-1").state().isRunning) {
                try await Task.sleep(for: .milliseconds(1))
            }
            let second = try await Self.output(runtime.runStreaming(
                agentID: agent.id, input: "second", attended: true, threadId: "thread-1"
            ))
            #expect(try await first.value == "first done")
            #expect(second == "second done")

            let saved = try await history.messages(threadId: "thread-1")
            #expect(saved.map(\.textContent) == ["first", "first done", "second", "second done"])
            #expect(await runtime.harness.openThreads == ["thread-1"])
            // The second run's request saw the whole first run.
            #expect(model.invocations.last?.messages.map(\.textContent).contains("first done") == true)
        }

        // MARK: Private

        private static func output(_ events: AsyncThrowingStream<AgentRunEvent, any Error>) async throws -> String {
            var output = ""
            for try await event in events {
                switch event {
                case let .finished(_, text): output = text
                case let .failed(reason): Issue.record("run failed: \(reason)")
                default: break
                }
            }
            return output
        }
    }

    // MARK: - DelayedProvider

    /// Waits before each call, so overlapping runs would interleave.
    private struct DelayedProvider: LLMProvider {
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
#endif
