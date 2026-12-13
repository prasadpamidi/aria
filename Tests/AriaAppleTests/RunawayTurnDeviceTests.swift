#if canImport(FoundationModels)

    import Aria
    import AriaApple
    import AriaTesting
    import FoundationModels
    import XCTest

    // MARK: - RunawayTurnDeviceTests

    /// S15b: what runs away on a turn that fails with the window full,
    /// no tool call made and a short transcript?
    ///
    /// The first many-tools opener, with the six tools the assembler
    /// picks from 200, several times in each of three shapes: tools with
    /// a free `argumentsJSON` string (the shape of Avyra's MCP bridge and
    /// the stress runner), the same tools with that string's length
    /// bounded by a `.pattern` guide, and no tools. Each trial streams,
    /// so the report says how much text the model produced before it
    /// failed. None, with tools offered and the window full, points at a
    /// tool call that never closed.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testRunawayArgumentsOnDevice suite:RunawayTurnDeviceTests`.
    /// `ARIA_STRESS_DEVICE_TRIALS` sets the trials per shape (default 6).
    @available(iOS 26.0, macOS 26.0, *)
    final class RunawayTurnDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["ARIA_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model for minutes; set ARIA_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testRunawayArgumentsOnDevice() async throws {
            guard #available(iOS 26.4, macOS 26.4, *) else {
                throw XCTSkip("tokenCount(for:) needs iOS / macOS 26.4")
            }
            let trials = ProcessInfo.processInfo.environment["ARIA_STRESS_DEVICE_TRIALS"].flatMap(Int.init) ?? 6
            let server = StressFixtures.mcpServer(toolCount: 200)
            let byName = Dictionary(uniqueKeysWithValues: server.map { ($0.definition.name, $0) })
            let opener = StressFixtures.manyToolsChat(toolCount: 200).turns[0].user
            let picked = await LexicalToolSelector().select(from: server.map(\.definition), query: opener, limit: 6)
                .compactMap { byName[$0.name]?.anyTool }
            let shapes: [(String, [any FoundationModels.Tool])] = [
                ("free argumentsJSON", picked.map { RunawayProbeTool(tool: $0) }),
                ("bounded argumentsJSON", picked.map { BoundedRunawayProbeTool(tool: $0) }),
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
            if let path = ProcessInfo.processInfo.environment["ARIA_STRESS_DEVICE_REPORT"] {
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

    // MARK: - BoundedRunawayProbeTool

    /// The same tool with the argument string's length bounded by its
    /// guide, so generation can't stay inside it.
    @available(iOS 26.0, macOS 26.0, *)
    private struct BoundedRunawayProbeTool: FoundationModels.Tool {
        @Generable
        struct Arguments: Codable {
            @Guide(
                description: "Arguments as a JSON object, or {} when none are needed.",
                .pattern(/\{[^{}]{0,240}\}/)
            )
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
