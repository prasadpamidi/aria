#if canImport(FoundationModels)

    import Aria
    import AriaApple
    import AriaTesting
    import FoundationModels
    import XCTest

    // MARK: - StressDeviceTests

    /// The stress scenarios against the real on-device model.
    ///
    /// The deterministic tier (`StressEvalTests`) says what the harness
    /// sends; only a real model says what that costs a device: how long
    /// a turn takes on turn 900, how hot the machine gets, whether the
    /// model still answers with the latest city. Same generated chats,
    /// same reference stack (Avyra's defaults), the model swapped for
    /// FoundationModels.
    ///
    /// Runs on a Mac only, through `bundle exec fastlane harness_stress`.
    /// Set `ARIA_STRESS_DEVICE_TURNS` to change the long chat's length
    /// (default 200) and `ARIA_STRESS_DEVICE_REPORT` to keep the
    /// Markdown.
    @available(iOS 26.0, macOS 26.0, *)
    final class StressDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            guard #available(iOS 26.0, macOS 26.0, *) else {
                throw XCTSkip("Requires iOS 26 / macOS 26 runtime")
            }
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["ARIA_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model for minutes; set ARIA_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(
                SystemLanguageModel.default.isAvailable,
                "Requires an available on-device model"
            )
        }

        func testLongChatOnDevice() async throws {
            let environment = ProcessInfo.processInfo.environment
            let turns = environment["ARIA_STRESS_DEVICE_TURNS"].flatMap(Int.init) ?? 200
            let run = await Self.run(StressFixtures.longChat(turns: turns))
            try Self.publish([run])
        }

        func testManyToolsOnDevice() async throws {
            var runs: [DeviceRun] = []
            for count in [50, 200] {
                await runs.append(Self.run(StressFixtures.manyToolsChat(toolCount: count)))
            }
            try Self.publish(runs)
        }

        func testLargeResultsOnDevice() async throws {
            var runs: [DeviceRun] = []
            for kilobytes in [50, 500] {
                await runs.append(Self.run(StressFixtures.largeResults(kilobytes: kilobytes, results: 4)))
            }
            try Self.publish(runs)
        }

        // MARK: Private

        /// One turn as the device saw it.
        private struct DeviceTurn {
            let milliseconds: Double
            let firstTokenMilliseconds: Double?
            let error: String?
            let answer: String
            let toolsCalled: [String]
            let thermal: String
            let expect: TurnExpectation
        }

        private struct DeviceRun {
            let script: ConversationScript
            let turns: [DeviceTurn]
            let peakResidentBytes: Int?
        }

        private static let systemPrompt = """
        You are a concise, helpful assistant.

        State only what the conversation or a tool result actually says. If a tool \
        fails or returns nothing, say so plainly rather than filling the gap.
        """

        private static func run(_ script: ConversationScript) async -> DeviceRun {
            let history = InMemoryChatHistory()
            let embedder = BagOfWordsEmbedder()
            let memory = DefaultMemoryStore(
                embedder: embedder,
                store: InMemoryVectorStore(dimensions: embedder.dimensions)
            )
            let probe = ConversationProbe()
            let tools = script.tools.map(\.anyTool)
            let configuration = ReferenceStackConfiguration.avyraDefaults.with {
                $0.systemPrompt = Self.systemPrompt
            }
            var turns: [DeviceTurn] = []
            for turn in script.turns {
                let provider = FoundationModelsProvider(
                    defaultInstructions: Self.systemPrompt,
                    typedTools: tools.map { tool in
                        { yield in StressPassthroughTool(tool: tool, yieldEvent: yield) }
                    }
                )
                let agent = ReferenceStack.agent(
                    configuration,
                    provider: provider,
                    tools: tools,
                    threadId: "device-\(script.name)",
                    history: history,
                    memory: memory,
                    probe: probe
                )
                await turns.append(Self.send(turn, to: agent))
                _ = probe.drain()
            }
            return DeviceRun(script: script, turns: turns, peakResidentBytes: ProcessFootprint.peakResidentBytes)
        }

        private static func send(_ turn: ConversationTurn, to agent: Agent) async -> DeviceTurn {
            let clock = ContinuousClock()
            let started = clock.now
            var firstToken: Duration?
            var answer = ""
            var called: [String] = []
            var failure: String?
            do {
                for try await event in agent.stream(.message(.user(turn.user))) {
                    switch event {
                    case let .textDelta(delta):
                        firstToken = firstToken ?? (clock.now - started)
                        answer += delta
                    case let .toolCallRequested(call):
                        called.append(call.name)
                    case let .error(error):
                        failure = String(describing: error)
                    default:
                        break
                    }
                }
            } catch {
                failure = failure ?? String(describing: error)
            }
            return DeviceTurn(
                milliseconds: Self.milliseconds(clock.now - started),
                firstTokenMilliseconds: firstToken.map(Self.milliseconds),
                error: failure,
                answer: answer,
                toolsCalled: called,
                thermal: Self.thermalState(),
                expect: turn.expect
            )
        }

        private static func publish(_ runs: [DeviceRun]) throws {
            var lines = ["## Stress tier on device (FoundationModels, Avyra defaults)", ""]
            lines.append(
                "| Script | Turns | Errors | ms/turn, 1st → last tenth | p95 ms | First token p50 ms "
                    + "| Recall in answers | Old value in answers | Right tool called | Thermal seen | Peak MB |"
            )
            lines.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
            for run in runs {
                lines.append(Self.row(run))
            }
            for run in runs {
                for (index, turn) in run.turns.enumerated() where turn.error != nil {
                    lines.append("- \(run.script.name) turn \(index + 1): \(turn.error?.prefix(120) ?? "")")
                }
            }
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["ARIA_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        private static func row(_ run: DeviceRun) -> String {
            let turns = run.turns
            let times = turns.map(\.milliseconds)
            let tenths = Self.tenths(times)
            let sorted = times.sorted()
            let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
            let firsts = turns.compactMap(\.firstTokenMilliseconds).sorted()
            let firstP50 = firsts.isEmpty ? 0 : firsts[firsts.count / 2]
            // End to end: does the reply mention what recall should
            // have surfaced, and does it repeat a value the user left?
            let probes = turns.filter { !$0.expect.recalled.isEmpty }
            let recalled = probes.filter { turn in
                turn.expect.recalled.allSatisfy { turn.answer.localizedCaseInsensitiveContains($0) }
            }
            let stale = probes.filter { turn in
                turn.expect.notRecalled.contains { turn.answer.localizedCaseInsensitiveContains($0) }
            }
            let toolTurns = turns.filter { !$0.expect.toolsOffered.isEmpty }
            let rightTool = toolTurns.filter { turn in turn.expect.toolsOffered.allSatisfy(turn.toolsCalled.contains) }
            let thermal = Set(turns.map(\.thermal)).sorted().joined(separator: ", ")
            let peak = run.peakResidentBytes.map { String($0 / 1_048_576) } ?? "-"
            return "| \(run.script.name) | \(turns.count) | \(turns.filter { $0.error != nil }.count) "
                + String(format: "| %.0f → %.0f | %.0f | %.0f ", tenths.first ?? 0, tenths.last ?? 0, p95, firstP50)
                + "| \(recalled.count) of \(probes.count) | \(stale.count) of \(probes.count) "
                + "| \(rightTool.count) of \(toolTurns.count) | \(thermal) | \(peak) |"
        }

        private static func tenths(_ values: [Double]) -> [Double] {
            guard values.count >= 10 else {
                return [values.reduce(0, +) / Double(max(1, values.count))]
            }
            return (0..<10).map { slice in
                let part = values[(slice * values.count / 10)..<((slice + 1) * values.count / 10)]
                return part.reduce(0, +) / Double(max(1, part.count))
            }
        }

        private static func milliseconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        }

        private static func thermalState() -> String {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: "nominal"
            case .fair: "fair"
            case .serious: "serious"
            case .critical: "critical"
            @unknown default: "unknown"
            }
        }
    }

    // MARK: - StressPassthroughTool

    /// Same bridge as `TaskEvalTests`' passthrough: an `AnyTool` the
    /// FoundationModels session can call, reporting each call back to
    /// the agent through the provider's event hook.
    @available(iOS 26.0, macOS 26.0, *)
    private struct StressPassthroughTool: FoundationModels.Tool {
        @Generable
        struct Arguments: Codable {
            @Guide(description: "Arguments as a JSON object, or {} when none are needed.")
            var argumentsJSON: String
        }

        typealias Output = String

        let tool: AnyTool
        let yieldEvent: @Sendable (ProviderEvent) -> Void

        var name: String { self.tool.definition.name }
        var description: String { self.tool.definition.description }

        func call(arguments _: Arguments) async throws -> String {
            let started = ContinuousClock.now
            let result = try await tool.invoke(.object([:]), ToolContext())
            self.yieldEvent(.toolCallExecuted(
                call: ToolCall(id: UUID().uuidString, name: self.name, arguments: .object([:])),
                result: ToolExecutionResult(
                    output: result,
                    isError: false,
                    duration: ContinuousClock.now - started
                )
            ))
            guard let data = try? result.canonicalData(),
                  let text = String(data: data, encoding: .utf8) else {
                return "{}"
            }
            return text
        }
    }

#endif
