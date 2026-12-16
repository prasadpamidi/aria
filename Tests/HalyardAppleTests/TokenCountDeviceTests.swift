#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import HalyardTesting
    import FoundationModels
    import XCTest

    // MARK: - TokenCountDeviceTests

    /// A1 on the real model: FoundationModels now reports each request's
    /// input tokens, counted by its own tokenizer, and its window from
    /// `contextSize`. The 24-turn `real-token-counts` chat runs with the
    /// bare heuristic and with a `TokenCalibration` learning from those
    /// reports, interleaved; the report gives, per arm, how far the
    /// assembler's estimate was from the model's count after the first
    /// three requests (S15c measured 0.69–2.0× before), and the turn
    /// times, so the cost of counting shows.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testTokenCountsOnDevice suite:TokenCountDeviceTests`.
    @available(iOS 26.4, macOS 26.4, *)
    final class TokenCountDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testTokenCountsOnDevice() async throws {
            let window = ProviderCapabilities.foundationModelsDefault.effectiveContextTokens ?? 0
            var lines = [
                "## Real token counts on device (A1)",
                "",
                "Window from `contextSize`: \(window) tokens. Error is |estimate − model| ÷ model, "
                    + "after the first \(HarnessHypotheses.calibrationWarmUp) requests.",
                "",
                "| Arm | Requests | Median error | Worst error | Worst under-count | Requests under | "
                    + "Model ÷ estimate (median) | Fit | Errors | ms/turn |",
                "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            var details: [String] = ["", "Each request as estimate/model, with the fit it was priced under:", ""]
            for calibrated in [false, true, true, false] {
                let run = await Self.run(calibrated: calibrated)
                lines.append(run.row)
                details.append("- \(calibrated ? "calibrated" : "heuristic"): " + run.detail)
            }
            lines += details
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        // MARK: Private

        private static let systemPrompt = "You are a concise, helpful assistant. Use the tools you are given."

        private static func run(calibrated: Bool) async -> (row: String, detail: String) {
            guard let script = ConversationFixtures.realTokenCounts.first else {
                return ("| no script |", "")
            }
            let calibration = calibrated ? TokenCalibration() : nil
            let history = InMemoryChatHistory()
            let embedder = BagOfWordsEmbedder()
            let memory = DefaultMemoryStore(
                embedder: embedder,
                store: InMemoryVectorStore(dimensions: embedder.dimensions)
            )
            let factories = Self.factories(for: script.tools)
            let configuration = ReferenceStackConfiguration.avyraDefaults.with { $0.systemPrompt = Self.systemPrompt }
            let reported = ReportedInput()
            var pairs: [(estimate: Int, real: Int)] = []
            var detail: [String] = []
            var errors = 0
            var elapsed = Duration.zero
            for turn in script.turns {
                let probe = ConversationProbe()
                let fitBefore = calibration?.fit
                let agent = ReferenceStack.agent(
                    configuration,
                    provider: UsageTap(
                        FoundationModelsProvider(defaultInstructions: Self.systemPrompt, typedTools: factories),
                        reported: reported
                    ),
                    tools: script.tools.map(\.anyTool),
                    threadId: "a1-device",
                    history: history,
                    memory: memory,
                    tokenCalibration: calibration,
                    probe: probe
                )
                let started = ContinuousClock.now
                do {
                    for try await _ in agent.stream(.message(.user(turn.user))) {}
                } catch {
                    errors += 1
                }
                elapsed += ContinuousClock.now - started
                let estimates = probe.drain().allocations.map(\.totalTokens)
                let reals = reported.drain()
                for (estimate, real) in zip(estimates, reals) {
                    pairs.append((estimate, real))
                    let fitText = fitBefore.map { String(format: "@%.2f+%d", $0.scale, $0.overhead) } ?? ""
                    detail.append("\(pairs.count): \(estimate)/\(real)\(fitText)")
                }
            }
            let row = Self.row(
                calibrated ? "calibrated" : "heuristic",
                pairs: pairs,
                fit: calibration?.fit,
                errors: errors,
                msPerTurn: (Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
                    / Double(script.turns.count)
            )
            return (row, detail.joined(separator: ", "))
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

        private static func row(
            _ label: String,
            pairs: [(estimate: Int, real: Int)],
            fit: TokenCalibration.Fit?,
            errors: Int,
            msPerTurn: Double
        ) -> String {
            let judged = pairs.dropFirst(HarnessHypotheses.calibrationWarmUp)
            let errorsSorted = judged.map { abs(Double($0.estimate - $0.real)) / Double(max(1, $0.real)) }.sorted()
            let under = judged.filter { $0.estimate < $0.real }
            let worstUnder = under.map { Double($0.real - $0.estimate) / Double($0.real) }.max()
            let ratios = judged.map { Double($0.real) / Double(max(1, $0.estimate)) }.sorted()
            func percent(_ value: Double?) -> String {
                value.map { String(format: "%.1f%%", $0 * 100) } ?? "–"
            }
            let median = errorsSorted.isEmpty ? nil : errorsSorted[errorsSorted.count / 2]
            let ratio = ratios.isEmpty ? "–" : String(format: "%.2f", ratios[ratios.count / 2])
            let fitText = fit.map { String(format: "%.2f× + %d", $0.scale, $0.overhead) } ?? "–"
            return "| \(label) | \(pairs.count) | \(percent(median)) | \(percent(errorsSorted.last)) "
                + "| \(percent(worstUnder)) | \(under.count) of \(judged.count) "
                + "| \(ratio) | \(fitText) | \(errors) | " + String(format: "%.0f", msPerTurn) + " |"
        }
    }

    // MARK: - ReportedInput

    /// Input tokens the provider reported, in request order.
    private final class ReportedInput: @unchecked Sendable {
        func add(_ tokens: Int) {
            self.lock.withLock { self.values.append(tokens) }
        }

        func drain() -> [Int] {
            self.lock.withLock {
                defer { self.values = [] }
                return self.values
            }
        }

        private let lock = NSLock()
        private var values: [Int] = []
    }

    // MARK: - UsageTap

    /// `inner`, noting each request's reported input tokens.
    @available(iOS 26.0, macOS 26.0, *)
    private struct UsageTap: LLMProvider {
        init(_ inner: FoundationModelsProvider, reported: ReportedInput) {
            self.inner = inner
            self.reported = reported
        }

        var capabilities: ProviderCapabilities {
            self.inner.capabilities
        }

        func stream(
            messages: [Message],
            tools: [ToolDefinition],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.tap(self.inner.stream(messages: messages, tools: tools, options: options))
        }

        func stream(
            messages: [Message],
            executableTools: [AnyTool],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.tap(self.inner.stream(messages: messages, executableTools: executableTools, options: options))
        }

        private let inner: FoundationModelsProvider
        private let reported: ReportedInput

        private func tap(
            _ events: AsyncThrowingStream<ProviderEvent, any Error>
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            let reported = self.reported
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        for try await event in events {
                            if case let .usage(usage) = event, usage.inputTokens > 0 {
                                reported.add(usage.inputTokens)
                            }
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
    }

#endif
