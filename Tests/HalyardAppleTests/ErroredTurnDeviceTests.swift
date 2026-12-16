#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import HalyardTesting
    import FoundationModels
    import XCTest

    // MARK: - ErroredTurnDeviceTests

    /// R1d on the real model: once a failed turn keeps the user's
    /// message, the next request can carry two user messages in a row,
    /// or a tool call and its result with no reply after them. Does
    /// FoundationModels answer such a request, and does the answer use
    /// the failed turn?
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testErroredTurnHistoryOnDevice suite:ErroredTurnDeviceTests`.
    @available(iOS 26.0, macOS 26.0, *)
    final class ErroredTurnDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testErroredTurnHistoryOnDevice() async throws {
            let trials = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TRIALS"].flatMap(Int.init) ?? 3
            var lines = [
                "## Errored turns in history (R1d)",
                "",
                "\(trials) trials per shape, no tools offered.",
                "",
                "| Shape | Trial | Outcome | Uses the failed turn | ms |",
                "| --- | --- | --- | --- | --- |",
            ]
            var failures = 0
            for shape in Self.shapes {
                for trial in 1...trials {
                    let result = await Self.trial(shape)
                    failures += result.failed ? 1 : 0
                    lines.append("| \(shape.label) | \(trial) | \(result.cells) |")
                }
            }
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
            XCTAssertEqual(failures, 0, markdown)
        }

        // MARK: Private

        private struct Shape {
            let label: String
            let messages: [Message]
            /// A word the answer contains when it used the failed turn.
            let expected: String
        }

        private static let systemPrompt = "You are a concise, helpful assistant."

        private static let shapes = [
            Shape(
                label: "two user messages in a row",
                messages: [
                    .user("Hi, can you help me plan a trip?"),
                    .assistant("Of course. Where would you like to go?"),
                    .user("I want to visit Lisbon in May"),
                    .user("Let's try that again: which city did I say, and when?"),
                ],
                expected: "lisbon"
            ),
            Shape(
                label: "tool call and result, then a new message",
                messages: [
                    .user("What's the weather in Lisbon?"),
                    .assistant(
                        "",
                        toolCalls: [ToolCall(id: "c1", name: "simplemcp__get_weather", arguments: ["city": "Lisbon"])]
                    ),
                    .tool(callId: "c1", text: #"{"city":"Lisbon","forecast":"sunny","high_c":24}"#),
                    .user("Let's try that again: what was the forecast?"),
                ],
                expected: "sunny"
            ),
        ]

        /// One fresh provider: whether it failed, and the outcome,
        /// whether the answer used the failed turn, and milliseconds as
        /// table cells.
        private static func trial(_ shape: Shape) async -> (failed: Bool, cells: String) {
            let provider = FoundationModelsProvider(defaultInstructions: Self.systemPrompt)
            let clock = ContinuousClock()
            let started = clock.now
            var text = ""
            var outcome = "answered"
            var failed = false
            do {
                let stream = provider.stream(
                    messages: shape.messages,
                    executableTools: [],
                    options: Halyard.GenerationOptions()
                )
                for try await event in stream {
                    if case let .textDelta(delta) = event {
                        text += delta
                    }
                }
            } catch {
                failed = true
                outcome = String(describing: error).prefix(80).replacingOccurrences(of: "|", with: "/")
            }
            let elapsed = clock.now - started
            let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            let uses = text.lowercased().contains(shape.expected) ? "yes" : "no"
            return (failed, "\(outcome) | \(uses) | \(String(format: "%.0f", ms))")
        }
    }

#endif
