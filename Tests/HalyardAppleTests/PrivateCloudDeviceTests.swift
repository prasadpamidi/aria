#if canImport(FoundationModels) && compiler(>=6.4)

    import Halyard
    import HalyardApple
    import HalyardTesting
    import FoundationModels
    import XCTest

    // MARK: - PrivateCloudDeviceTests

    /// A2 on the real service: a 30-turn chat on Private Cloud Compute
    /// with the on-device model behind it
    /// (`TieredLLMProvider.withFallback`). Three turns get an injected
    /// outage: out of quota before the request, the network lost after a
    /// tool ran, and the service down on a plain turn. The report gives
    /// the service's availability, quota and window, each turn's tier,
    /// errors, tool runs and time, and one reply with a light reasoning
    /// level.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false suite:PrivateCloudDeviceTests`.
    @available(iOS 27.0, macOS 27.0, *)
    final class PrivateCloudDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
        }

        func testPrivateCloudChatOnDevice() async throws {
            let model = PrivateCloudComputeLanguageModel()
            var lines = ["## Private Cloud Compute chat with on-device fallback (A2)", ""]
            lines.append("- Availability: \(String(describing: model.availability))")
            lines.append("- Quota: \(String(describing: model.quotaUsage.status))")
            lines.append("- Capabilities: \(Self.capabilityNames(model.capabilities))")
            let toolRuns = PCCCounter()
            let cloud: FoundationModelsProvider
            do {
                cloud = try await FoundationModelsProvider.privateCloudCompute(
                    model: model,
                    defaultInstructions: Self.systemPrompt,
                    typedTools: Self.factories(for: Self.script.tools),
                    onToolInvocation: { _ in toolRuns.add() }
                )
            } catch {
                lines.append("- Not available: \(error)")
                try Self.write(lines)
                throw XCTSkip("Private Cloud Compute is unavailable: \(error)")
            }
            lines.append("- Window from `contextSize`: \(cloud.capabilities.effectiveContextTokens ?? 0) tokens")
            let chat = await Self.chat(cloud: cloud, toolRuns: toolRuns)
            lines += [
                "",
                "| Turns | Errors | Answered on device | Injected outages answered | Tool runs beyond the script | ms/turn |",
                "| --- | --- | --- | --- | --- | --- |",
                chat.row,
                "",
                "Each turn: " + chat.detail,
            ]
            lines.append("")
            lines.append(await Self.reasoningLine(cloud))
            try Self.write(lines)
            XCTAssertEqual(chat.errors, 0, "Every turn answers, on the server or on device")
        }

        // MARK: Private

        private struct ChatResult {
            let row: String
            let detail: String
            let errors: Int
        }

        private static let systemPrompt = "You are a concise, helpful assistant. Use the tools you are given."

        /// The 24 real-token-count turns and their first six again.
        private static var script: ConversationScript {
            let base = ConversationFixtures.realTokenCounts[0]
            return ConversationScript(
                name: "pcc-chat-30",
                tools: base.tools,
                turns: base.turns + base.turns.prefix(6)
            )
        }

        /// Turns that get an outage: before the request, after a tool
        /// ran, and on a plain turn.
        private static let outages: [Int: InjectedOutage.Kind] = [
            5: .before(.quotaExceeded),
            14: .afterTool(.networkUnavailable),
            21: .before(.serviceUnavailable),
        ]

        private static func chat(cloud: FoundationModelsProvider, toolRuns: PCCCounter) async -> ChatResult {
            let script = Self.script
            let history = InMemoryChatHistory()
            let embedder = BagOfWordsEmbedder()
            let memory = DefaultMemoryStore(
                embedder: embedder,
                store: InMemoryVectorStore(dimensions: embedder.dimensions)
            )
            let device = FoundationModelsProvider(
                defaultInstructions: Self.systemPrompt,
                typedTools: Self.factories(for: script.tools),
                onToolInvocation: { _ in toolRuns.add() }
            )
            let configuration = ReferenceStackConfiguration.avyraDefaults.with { $0.systemPrompt = Self.systemPrompt }
            var errors = 0
            var onDevice = 0
            var injectedAnswered = 0
            var repeats = 0
            var elapsed = Duration.zero
            var detail: [String] = []
            for (index, turn) in script.turns.enumerated() {
                let probe = ConversationProbe()
                let escalations = PCCCounter()
                let primary: any LLMProvider = Self.outages[index].map { InjectedOutage(cloud, kind: $0) } ?? cloud
                let provider = TieredLLMProvider.withFallback(
                    primary: primary,
                    fallback: device,
                    onEscalation: { _ in escalations.add() }
                )
                let agent = ReferenceStack.agent(
                    configuration,
                    provider: provider,
                    tools: script.tools.map(\.anyTool),
                    threadId: "a2-device",
                    history: history,
                    memory: memory,
                    probe: probe
                )
                let started = ContinuousClock.now
                let (answer, failure) = await Self.send(turn.user, to: agent)
                elapsed += ContinuousClock.now - started
                let runs = toolRuns.drain() + probe.drain().toolInvocations.count
                repeats += max(0, runs - turn.calls.count)
                let fellBack = escalations.value > 0
                onDevice += fellBack ? 1 : 0
                let answered = failure == nil && !answer.isEmpty
                errors += answered ? 0 : 1
                if Self.outages[index] != nil, answered, fellBack {
                    injectedAnswered += 1
                }
                let tier = fellBack ? "device" : "pcc"
                detail.append("\(index + 1) \(tier) \(runs) runs" + (failure.map { " ERROR \($0)" } ?? ""))
            }
            let msPerTurn = (Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
                / Double(script.turns.count)
            let row = "| \(script.turns.count) | \(errors) | \(onDevice) | \(injectedAnswered) of \(Self.outages.count) "
                + "| \(repeats) | " + String(format: "%.0f", msPerTurn) + " |"
            return ChatResult(row: row, detail: detail.joined(separator: ", "), errors: errors)
        }

        /// The answer `agent` streamed to `user`, or what failed.
        private static func send(_ user: String, to agent: Agent) async -> (answer: String, failure: String?) {
            var answer = ""
            do {
                for try await event in agent.stream(.message(.user(user))) {
                    if case let .textDelta(chunk) = event {
                        answer += chunk
                    }
                }
            } catch {
                guard let failure = (error as? AgentError)?.providerFailure else {
                    return (answer, String(describing: error).prefix(160).description)
                }
                return (answer, "\(failure.kind): " + failure.message.prefix(160))
            }
            return (answer, nil)
        }

        /// One reply with a light reasoning level, and what it cost.
        private static func reasoningLine(_ cloud: FoundationModelsProvider) async -> String {
            var text = ""
            var usage: TokenUsage?
            do {
                let stream = cloud.stream(
                    messages: [.user("In two sentences, why is the sky blue?")],
                    tools: [],
                    options: Halyard.GenerationOptions(reasoningLevel: .light)
                )
                for try await event in stream {
                    switch event {
                    case let .textDelta(chunk): text += chunk
                    case let .usage(reported): usage = reported
                    default: break
                    }
                }
            } catch {
                return "- Reasoning level light: ERROR \(error)"
            }
            let tokens = usage.map { "\($0.inputTokens) in, \($0.outputTokens) out" } ?? "no usage"
            return "- Reasoning level light: \(text.count) characters, \(tokens)"
        }

        private static func capabilityNames(_ capabilities: LanguageModelCapabilities) -> String {
            let named: [(LanguageModelCapabilities.Capability, String)] = [
                (.toolCalling, "tool calling"),
                (.guidedGeneration, "guided generation"),
                (.vision, "vision"),
                (.reasoning, "reasoning"),
            ]
            return named.filter { capabilities.contains($0.0) }.map(\.1).joined(separator: ", ")
        }

        private static func factories(for tools: [ScriptedTool]) -> [FoundationModelsToolFactory] {
            tools.map { tool in
                let anyTool = tool.anyTool
                let factory: FoundationModelsToolFactory = { @Sendable yield in
                    StressPassthroughTool(tool: anyTool, yieldEvent: yield)
                }
                return factory
            }
        }

        private static func write(_ lines: [String]) throws {
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }
    }

    // MARK: - PCCCounter

    final class PCCCounter: @unchecked Sendable {
        func add() {
            self.lock.withLock { self.count += 1 }
        }

        var value: Int {
            self.lock.withLock { self.count }
        }

        func drain() -> Int {
            self.lock.withLock {
                defer { self.count = 0 }
                return self.count
            }
        }

        private let lock = NSLock()
        private var count = 0
    }

    // MARK: - InjectedOutage

    /// `inner`, failing the way a server model does: before the request,
    /// or once a tool it ran has taken effect.
    @available(iOS 27.0, macOS 27.0, *)
    private struct InjectedOutage: LLMProvider {
        enum Kind {
            case before(ProviderFailureKind)
            case afterTool(ProviderFailureKind)
        }

        init(_ inner: any LLMProvider, kind: Kind) {
            self.inner = inner
            self.kind = kind
        }

        var capabilities: ProviderCapabilities {
            self.inner.capabilities
        }

        func stream(
            messages: [Message],
            tools: [ToolDefinition],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.failing(self.inner.stream(messages: messages, tools: tools, options: options))
        }

        func stream(
            messages: [Message],
            executableTools: [AnyTool],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.failing(self.inner.stream(messages: messages, executableTools: executableTools, options: options))
        }

        private let inner: any LLMProvider
        private let kind: Kind

        private func failing(
            _ events: AsyncThrowingStream<ProviderEvent, any Error>
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            let kind = self.kind
            return AsyncThrowingStream { continuation in
                let task = Task {
                    switch kind {
                    case let .before(failure):
                        continuation.finish(throwing: Self.error(failure))
                    case let .afterTool(failure):
                        do {
                            for try await event in events {
                                continuation.yield(event)
                                if case .toolCallExecuted = event {
                                    continuation.finish(throwing: Self.error(failure))
                                    return
                                }
                            }
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        private static func error(_ kind: ProviderFailureKind) -> AgentError {
            .providerRejected(ProviderFailure(kind: kind, message: "Injected \(kind) (A2 device test)"))
        }
    }

#endif
