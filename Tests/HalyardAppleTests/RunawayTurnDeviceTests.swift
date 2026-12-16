#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import HalyardTesting
    import FoundationModels
    import XCTest

    // MARK: - RunawayTurnDeviceTests

    /// S15b: what runs away on a turn that fails with the window full,
    /// no tool call made and a short transcript?
    ///
    /// The first many-tools opener, with the six tools the assembler
    /// picks from 200, several times in two shapes: tools with a free
    /// `argumentsJSON` string (the shape of Avyra's MCP bridge and the
    /// stress runner) and no tools. (A third shape bounded the string's
    /// length with a `.pattern` guide; FoundationModels refused it with
    /// "A generation guide with an unsupported pattern was used".) Each trial streams,
    /// so the report says how much text the model produced before it
    /// failed. None, with tools offered and the window full, points at a
    /// tool call that never closed.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testRunawayArgumentsOnDevice suite:RunawayTurnDeviceTests`.
    /// `HALYARD_STRESS_DEVICE_TRIALS` sets the trials per shape (default 6).
    @available(iOS 26.0, macOS 26.0, *)
    final class RunawayTurnDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model for minutes; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testRunawayArgumentsOnDevice() async throws {
            guard #available(iOS 26.4, macOS 26.4, *) else {
                throw XCTSkip("tokenCount(for:) needs iOS / macOS 26.4")
            }
            let trials = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TRIALS"].flatMap(Int.init) ?? 6
            let server = StressFixtures.mcpServer(toolCount: 200)
            let byName = Dictionary(uniqueKeysWithValues: server.map { ($0.definition.name, $0) })
            let opener = StressFixtures.manyToolsChat(toolCount: 200).turns[0].user
            let picked = await LexicalToolSelector().select(from: server.map(\.definition), query: opener, limit: 6)
                .compactMap { byName[$0.name]?.anyTool }
            let shapes: [(String, [any FoundationModels.Tool])] = [
                ("free argumentsJSON", picked.map { RunawayProbeTool(tool: $0) }),
                ("no tools", []),
            ]
            var lines = [
                "## Runaway turns (S15b)",
                "",
                "\"\(opener)\", six tools picked from 200, \(trials) trials per shape, reply cap "
                    + "\(FoundationModelsProvider.defaultMaximumResponseTokens).",
                "",
                "| Shape | Trial | Outcome | Calls | Text chars | Transcript tokens | ms |",
                "| --- | --- | --- | --- | --- | --- | --- |",
            ]
            for (label, tools) in shapes {
                for trial in 1...trials {
                    let row = try await Self.trial(opener, tools: tools)
                    lines.append("| \(label) | \(trial) | \(row) |")
                }
            }
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        /// S15b: the runaway guard's retry path on the real model.
        ///
        /// Runaways are random, so this forces the path instead: the
        /// guard's silence limit is set below the model's first token
        /// (`HALYARD_GUARD_SILENCE_MS`, default 300 ms), so every attempt
        /// with tools is cut short and the last, with no tools and no
        /// deadline, has to answer. It shows that a cut-short session
        /// stops (or doesn't) and whether the next attempt waits behind
        /// it: total time should be about two limits plus one plain
        /// answer, not two runaways.
        func testRunawayGuardOnDevice() async throws {
            let trials = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TRIALS"].flatMap(Int.init) ?? 6
            let silence = ProcessInfo.processInfo.environment["HALYARD_GUARD_SILENCE_MS"].flatMap(Int.init) ?? 300
            let server = StressFixtures.mcpServer(toolCount: 200)
            let byName = Dictionary(uniqueKeysWithValues: server.map { ($0.definition.name, $0) })
            let opener = StressFixtures.manyToolsChat(toolCount: 200).turns[0].user
            let picked = await LexicalToolSelector().select(from: server.map(\.definition), query: opener, limit: 6)
                .compactMap { byName[$0.name]?.anyTool }
            let factories: [FoundationModelsToolFactory] = picked.map { tool in
                { @Sendable _ in RunawayProbeTool(tool: tool) }
            }
            var lines = [
                "## Runaway guard on device (S15b)",
                "",
                "\"\(opener)\", six tools, silence limit \(silence) ms, \(trials) trials.",
                "",
                "| Trial | Outcome | Text chars | ms | Attempts |",
                "| --- | --- | --- | --- | --- |",
            ]
            for trial in 1...trials {
                let attempts = AttemptNotes()
                let provider = FoundationModelsProvider(
                    defaultInstructions: Self.systemPrompt,
                    typedTools: factories,
                    runawayGuard: RunawayGuard(
                        silenceLimit: .milliseconds(silence),
                        report: { attempts.add($0) }
                    )
                )
                let clock = ContinuousClock()
                let started = clock.now
                var text = ""
                var outcome = "answered"
                do {
                    let stream = provider.stream(
                        messages: [.user(opener)],
                        executableTools: picked,
                        options: Halyard.GenerationOptions()
                    )
                    for try await event in stream {
                        if case let .textDelta(delta) = event {
                            text += delta
                        }
                    }
                } catch {
                    outcome = String(describing: error).prefix(80).replacingOccurrences(of: "|", with: "/")
                }
                let elapsed = clock.now - started
                let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                lines.append(
                    "| \(trial) | \(outcome) | \(text.count) | \(String(format: "%.0f", ms)) | "
                        + attempts.summary + " |"
                )
            }
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        // MARK: Private

        private static let systemPrompt = """
        You are a concise, helpful assistant.

        State only what the conversation or a tool result actually says. If a tool \
        fails or returns nothing, say so plainly rather than filling the gap.
        """

        /// One fresh session: outcome, calls, text chars, transcript
        /// tokens and milliseconds, as table cells.
        @available(iOS 26.4, macOS 26.4, *)
        private static func trial(_ prompt: String, tools: [any FoundationModels.Tool]) async throws -> String {
            let session = LanguageModelSession(tools: tools, instructions: Self.systemPrompt)
            let clock = ContinuousClock()
            let started = clock.now
            var text = 0
            var outcome = "answered"
            do {
                let stream = session.streamResponse(
                    to: prompt,
                    options: FoundationModels.GenerationOptions(
                        maximumResponseTokens: FoundationModelsProvider.defaultMaximumResponseTokens
                    )
                )
                for try await snapshot in stream {
                    text = String(describing: snapshot.content).count
                }
            } catch {
                outcome = String(String(describing: error).prefix(100))
            }
            let elapsed = clock.now - started
            let calls = session.transcript.reduce(0) { count, entry in
                if case let .toolCalls(made) = entry {
                    return count + made.count
                }
                return count
            }
            let tokens = try await SystemLanguageModel.default.tokenCount(for: session.transcript)
            let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            return "\(outcome) | \(calls) | \(text) | \(tokens) | " + String(format: "%.0f", milliseconds)
        }
    }

    // MARK: - AttemptNotes

    @available(iOS 26.0, macOS 26.0, *)
    private final class AttemptNotes: @unchecked Sendable {
        // MARK: Internal

        var summary: String {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.notes.joined(separator: " → ")
        }

        func add(_ report: RunawayGuard.AttemptReport) {
            let ms = Double(report.elapsed.components.seconds) * 1000
                + Double(report.elapsed.components.attoseconds) / 1e15
            let note = "\(report.attempt) \(report.outcome) \(String(format: "%.0f", ms)) ms"
            self.lock.lock()
            self.notes.append(note.replacingOccurrences(of: "|", with: "/"))
            self.lock.unlock()
        }

        // MARK: Private

        private let lock = NSLock()
        private var notes: [String] = []
    }

    // MARK: - RunawayProbeTool

    /// A tool with a free `argumentsJSON` string, as Avyra's MCP bridge
    /// declares it.
    @available(iOS 26.0, macOS 26.0, *)
    private struct RunawayProbeTool: FoundationModels.Tool {
        @Generable
        struct Arguments: Codable {
            @Guide(description: "Arguments as a JSON object, or {} when none are needed.")
            var argumentsJSON: String
        }

        typealias Output = String

        let tool: AnyTool

        var name: String { self.tool.definition.name }
        var description: String { self.tool.definition.description }

        func call(arguments _: Arguments) async throws -> String {
            "ok from \(self.name)"
        }
    }

#endif
