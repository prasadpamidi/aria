#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import HalyardTesting
    import FoundationModels
    import XCTest

    // MARK: - BackgroundDeviceTests

    /// H3 on the real model: a `Session` on FoundationModels sent to the
    /// background mid-reply and inside a tool call, then woken, or killed
    /// and relaunched. Does the stop land fast, does nothing reach the
    /// app while away, and does the turn finish once, with its side
    /// effect run once?
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testBackgroundingOnDevice suite:BackgroundDeviceTests`.
    @available(iOS 26.0, macOS 26.0, *)
    final class BackgroundDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testBackgroundingOnDevice() async throws {
            let trials = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TRIALS"].flatMap(Int.init) ?? 3
            var lines = [
                "## Backgrounding (H3)",
                "",
                "\(trials) trials per moment. Stop ms: from the stop asked to the turn stopped. "
                    + "Away: events that reached the app while away.",
                "",
                "| Moment | Trial | Cut | Stop ms | Away | Cut reply kept | Effects | Outcome | Answer chars | ms |",
                "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            var failures = 0
            var toolTrials = 0
            for moment in Moment.allCases {
                for trial in 1...trials {
                    let result = await Self.trial(moment)
                    failures += result.failed ? 1 : 0
                    toolTrials += moment.usesTool && !result.inconclusive ? 1 : 0
                    lines.append("| \(moment.rawValue) | \(trial) | \(result.cells) |")
                }
            }
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
            XCTAssertEqual(failures, 0, markdown)
            // A trial whose model never called the tool says nothing
            // about backgrounding; at least one must reach the tool.
            XCTAssertGreaterThan(toolTrials, 0, "the model never called the tool:\n" + markdown)
        }

        // MARK: Private

        private enum Moment: String, CaseIterable {
            case midReply = "mid-reply, back"
            case inTool = "in a tool call, back"
            case killedMidReply = "mid-reply, killed"
            case killedInTool = "in a tool call, killed"

            var usesTool: Bool {
                self == .inTool || self == .killedInTool
            }

            var killed: Bool {
                self == .killedMidReply || self == .killedInTool
            }

            var question: String {
                self.usesTool
                    ? "Use the notes tool to save a note with the text 'buy milk'. Then confirm it in one sentence."
                    : "Describe a walk along the coast of Portugal in six sentences."
            }
        }

        private struct TrialResult {
            let failed: Bool
            let inconclusive: Bool
            let cells: String
        }

        private static let systemPrompt = "You are a concise, helpful assistant."

        private static func trial(_ moment: Moment) async -> TrialResult {
            let stores = (history: InMemoryChatHistory(), ledger: InMemoryToolCallLedger())
            let effects = Effects()
            let tool = Self.noteTool(effects)
            let session = Self.session(stores, tools: moment.usesTool ? [tool] : [], effects: effects)
            let clock = ContinuousClock()
            let started = clock.now
            let seen = Seen()
            let turn = Task { await seen.read(session.send(.message(.user(moment.question)))) }
            // Wait for the moment: the first reply text, or the tool running.
            for _ in 0..<6000 {
                if moment.usesTool ? effects.started : !seen.text.isEmpty {
                    break
                }
                if seen.done {
                    break
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            let asked = clock.now
            let report = await session.suspend()
            let stopMs = Self.ms(clock.now - asked)
            let atStop = seen.events
            try? await Task.sleep(for: .milliseconds(500))
            let away = seen.events - atStop
            var answer = seen.text
            var outcome = "answered"
            if moment.killed {
                turn.cancel()
                _ = await turn.value
                let relaunched = Self.session(stores, tools: moment.usesTool ? [tool] : [], effects: effects)
                let again = Seen()
                await again.read(relaunched.finishCutTurn())
                answer = again.text.isEmpty ? answer : again.text
                outcome = again.error ?? outcome
            } else {
                await session.wake()
                await turn.value
                answer = seen.text
                outcome = seen.error ?? outcome
            }
            let saved = await (try? stores.history.messages(threadId: "bg")) ?? []
            let kept = saved.contains(where: \.isInterruptedReply)
            // The model answered without calling the tool: the stop came
            // after the turn, so the trial tests nothing (inconclusive).
            let inconclusive = moment.usesTool && !effects.started
            if inconclusive {
                outcome = "inconclusive: tool not called"
            }
            let failed = !inconclusive
                && (outcome != "answered" || away > 0 || (moment.usesTool && effects.count != 1))
            let cells = [
                report.cutTurn ? "yes" : "no",
                "\(stopMs)",
                "\(away)",
                kept ? "yes" : "no",
                moment.usesTool ? "\(effects.count)" : "-",
                outcome.prefix(60).replacingOccurrences(of: "|", with: "/"),
                "\(answer.count)",
                "\(Self.ms(clock.now - started))",
            ]
            return TrialResult(failed: failed, inconclusive: inconclusive, cells: cells.joined(separator: " | "))
        }

        private static func session(
            _ stores: (history: InMemoryChatHistory, ledger: InMemoryToolCallLedger),
            tools: [AnyTool],
            effects: Effects
        ) -> Session {
            // FoundationModels runs typed tools; the session's AnyTool
            // selects it by name (as Avyra's bridge does).
            let factory: FoundationModelsToolFactory = { @Sendable _ in NoteTool(effects: effects) }
            return Session(
                parts: SessionParts(threadId: "bg", history: stores.history, toolCallLedger: stores.ledger),
                provider: FoundationModelsProvider(
                    defaultInstructions: Self.systemPrompt,
                    typedTools: tools.isEmpty ? [] : [factory]
                ),
                tools: tools,
                blueprint: .standard(StandardSessionOptions(systemPrompt: Self.systemPrompt))
            )
        }

        static let noteDefinition = ToolDefinition(
            name: "notes__add_note",
            description: "Save a note for the user.",
            inputSchema: .object(
                properties: ["text": .string(description: "The note's text")],
                required: ["text"]
            ),
            effect: .sideEffecting
        )

        /// The session's handle on the note tool; FoundationModels runs
        /// `NoteTool`, which saves a note after 1.5 s: long enough to
        /// background inside it.
        private static func noteTool(_ effects: Effects) -> AnyTool {
            AnyTool(definition: Self.noteDefinition) { _, _ in
                await NoteTool.save(effects)
                return .object(["saved": .bool(true)])
            }
        }

        private static func ms(_ duration: Duration) -> Int {
            Int(Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15)
        }
    }

    // MARK: - NoteTool

    @available(iOS 26.0, macOS 26.0, *)
    private struct NoteTool: FoundationModels.Tool {
        @Generable
        struct Arguments: Codable {
            @Guide(description: "The note's text")
            var text: String
        }

        typealias Output = String

        let effects: Effects

        var name: String { BackgroundDeviceTests.noteDefinition.name }
        var description: String { BackgroundDeviceTests.noteDefinition.description }

        static func save(_ effects: Effects) async {
            effects.start()
            try? await Task.sleep(for: .milliseconds(1500))
            effects.record()
        }

        func call(arguments _: Arguments) async throws -> String {
            await Self.save(self.effects)
            return #"{"saved": true}"#
        }
    }

    // MARK: - Effects

    private final class Effects: @unchecked Sendable {
        // MARK: Internal

        var started: Bool {
            self.lock.withLock { self.began }
        }

        var count: Int {
            self.lock.withLock { self.done }
        }

        func start() {
            self.lock.withLock { self.began = true }
        }

        func record() {
            self.lock.withLock { self.done += 1 }
        }

        // MARK: Private

        private let lock = NSLock()
        private var began = false
        private var done = 0
    }

    // MARK: - Seen

    /// What a turn's stream delivered to the app.
    private final class Seen: @unchecked Sendable {
        // MARK: Internal

        var text: String {
            self.lock.withLock { self.collected }
        }

        var events: Int {
            self.lock.withLock { self.count }
        }

        var error: String? {
            self.lock.withLock { self.failure }
        }

        var done: Bool {
            self.lock.withLock { self.finished }
        }

        func read(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async {
            do {
                for try await event in stream {
                    self.lock.withLock {
                        self.count += 1
                        switch event {
                        case let .textDelta(delta):
                            self.collected += delta
                        case let .error(error):
                            self.failure = String(describing: error)
                        default:
                            break
                        }
                    }
                }
            } catch {
                self.lock.withLock { self.failure = self.failure ?? String(describing: error) }
            }
            self.lock.withLock { self.finished = true }
        }

        // MARK: Private

        private let lock = NSLock()
        private var collected = ""
        private var count = 0
        private var failure: String?
        private var finished = false
    }

#endif
