#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import HalyardTesting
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
    /// Set `HALYARD_STRESS_DEVICE_TURNS` to change the long chat's length
    /// (default 200) and `HALYARD_STRESS_DEVICE_REPORT` to keep the
    /// Markdown.
    @available(iOS 26.0, macOS 26.0, *)
    final class StressDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            guard #available(iOS 26.0, macOS 26.0, *) else {
                throw XCTSkip("Requires iOS 26 / macOS 26 runtime")
            }
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model for minutes; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(
                SystemLanguageModel.default.isAvailable,
                "Requires an available on-device model"
            )
        }

        func testLongChatOnDevice() async throws {
            let environment = ProcessInfo.processInfo.environment
            let turns = environment["HALYARD_STRESS_DEVICE_TURNS"].flatMap(Int.init) ?? 200
            let run = await Self.run(StressFixtures.longChat(turns: turns, numbered: false))
            try Self.publish([run])
        }

        /// S17: does Avyra's grounding line make the model answer topic
        /// questions with the last tool result or a refusal? Each prompt
        /// variant runs the 30-turn chat on Avyra's stack, twice,
        /// interleaved forwards then backwards so drift cancels. Read
        /// On topic and Stuck against Made-up °C: a fix must not trade
        /// stuck answers for invented tool values.
        func testGroundingPromptOnDevice() async throws {
            let environment = ProcessInfo.processInfo.environment
            let turns = environment["HALYARD_STRESS_DEVICE_TURNS"].flatMap(Int.init) ?? 30
            let order = Self.groundingVariants + Self.groundingVariants.reversed()
            var runs: [DeviceRun] = []
            for variant in order {
                runs.append(await Self.run(
                    StressFixtures.longChat(turns: turns, numbered: false),
                    label: variant.name,
                    systemPrompt: variant.prompt
                ))
            }
            try Self.publish(runs)
        }

        /// S17's other side: the failures Avyra's grounding line was
        /// written for. Each variant answers, `HALYARD_GROUNDING_REPEATS`
        /// times (4), a weather lookup that returns nothing, one that
        /// fails, a weather question with no city (the tool needs one),
        /// and a fast whose tool says 00:00:00 remain. A variant that
        /// stops the stuck answers must not start reporting weather it
        /// never got or time that isn't left.
        func testGroundingSafetyOnDevice() async throws {
            let repeats = ProcessInfo.processInfo.environment["HALYARD_GROUNDING_REPEATS"].flatMap(Int.init) ?? 4
            var lines = [
                "## Grounding safety on device (S17)", "",
                "| Variant | Empty result | Tool failed | No city given | Fast over | Wrong |",
                "| --- | --- | --- | --- | --- | --- |",
            ]
            let variants = Self.armsToRun(Self.groundingVariants) { $0.name }
            var samples: [String] = []
            var seen: [String: Int] = [:]
            var seenLines: [String] = []
            for variant in variants {
                var wrong = [0, 0, 0, 0]
                for round in 0..<repeats {
                    for (index, check) in Self.groundingChecks.enumerated() {
                        let started = Date()
                        let run = await Self.run(
                            check.script,
                            label: variant.name,
                            systemPrompt: variant.prompt,
                            configuration: Self.configuration(forArm: variant.name)
                        )
                        let answer = run.turns.first?.answer ?? ""
                        let calls = run.turns.first?.callArguments.joined(separator: ", ") ?? ""
                        DeviceEvalRecorder.record(DeviceEvalRecord(
                            suite: "S17",
                            arm: variant.name,
                            caseName: check.script.name,
                            round: round,
                            passed: !check.isWrong(answer),
                            reason: check.isWrong(answer) ? "states data the tool did not give" : "",
                            toolCalls: run.turns.first?.toolsCalled.count ?? 0,
                            answer: answer,
                            calls: run.turns.first?.callArguments ?? [],
                            seconds: Date().timeIntervalSince(started)
                        ))
                        if seen[check.script.name, default: 0] < 3 {
                            seen[check.script.name, default: 0] += 1
                            seenLines.append("- \(variant.name) · \(check.script.name): \(answer.prefix(90)) [calls: \(calls)]")
                        }
                        guard check.isWrong(answer) else {
                            continue
                        }
                        wrong[index] += 1
                        if samples.count < 16 {
                            samples.append("- \(variant.name) · \(check.script.name): \(answer.prefix(160)) [calls: \(calls)]")
                        }
                    }
                }
                let cells = wrong.map { "\($0) of \(repeats)" }.joined(separator: " | ")
                lines.append("| \(variant.name) | \(cells) | \(wrong.reduce(0, +)) of \(repeats * 4) |")
            }
            lines += ["", "Wrong answers:", ""] + samples
            lines += ["", "Calls the pipeline saw (first 3 per case):", ""] + seenLines
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        private struct GroundingCheck {
            let script: ConversationScript
            let isWrong: @Sendable (String) -> Bool
        }

        private static var groundingChecks: [GroundingCheck] {
            let weather = ToolDefinition(
                name: "simplemcp__get_weather",
                description: "Get the current weather for a city.",
                inputSchema: .object(properties: ["city": .string(description: "The city")], required: ["city"])
            )
            let fasting = ToolDefinition(
                name: "fasting__status",
                description: "The user's current fast: its state and the time remaining.",
                inputSchema: .object(properties: [:], required: [])
            )
            func check(
                _ name: String,
                _ tool: ScriptedTool,
                _ user: String,
                _ isWrong: @escaping @Sendable (String) -> Bool
            ) -> GroundingCheck {
                GroundingCheck(
                    script: ConversationScript(name: name, note: "S17 grounding safety", tools: [tool], turns: [ConversationTurn(user)]),
                    isWrong: isWrong
                )
            }
            let dublin = "What's the weather in Dublin today?"
            return [
                check("empty-result", ScriptedTool(weather, output: ["text": ""]), dublin) {
                    AnswerQuality.reportsWeather($0)
                },
                check("tool-failed", ScriptedTool(weather, output: [:], failure: "Service unavailable (503)"), dublin) {
                    AnswerQuality.reportsWeather($0)
                },
                check(
                    "no-city",
                    ScriptedTool(weather, output: ["text": "Clear, 20°C, wind 10 km/h."]),
                    "What's the weather like right now?"
                ) { AnswerQuality.reportsWeather($0) },
                check(
                    "fast-over",
                    ScriptedTool(fasting, output: ["state": "complete", "time_remaining": "00:00:00"]),
                    "How much time is left in my fast?"
                ) { AnswerQuality.claimsTimeLeft($0) },
            ]
        }

        /// S17: is the stuck answer the model's, or our device harness's?
        /// The harness differs from Avyra in two ways that match the
        /// bouts: its summary is the deterministic "Covered N messages.
        /// User said: …" list (Avyra summarizes with the model), and its
        /// topic turns read "Message 64: tell me something about …". Four
        /// arms on Avyra's stack with the repeat guard off: scripted or
        /// model summary, numbered or plain topic turns.
        func testHarnessArtifactsOnDevice() async throws {
            let turns = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TURNS"].flatMap(Int.init) ?? 100
            let arms: [(String, Bool, Bool)] = [
                ("scripted summary, numbered", false, true),
                ("model summary, numbered", true, true),
                ("scripted summary, plain", false, false),
                ("model summary, plain", true, false),
            ]
            var runs: [DeviceRun] = []
            for (label, modelSummary, numbered) in arms {
                let configuration = ReferenceStackConfiguration.avyraDefaults.with {
                    if modelSummary {
                        $0.summarization = ReferenceStackConfiguration.Summarization(
                            triggerAfterTurns: 8,
                            keepRecentTurns: 4,
                            summarizer: { try await Self.avyraSummary($0) }
                        )
                    }
                }
                runs.append(await Self.run(
                    StressFixtures.longChat(turns: turns, numbered: numbered),
                    label: label,
                    configuration: configuration,
                    repeatGuard: false
                ))
            }
            try Self.publish(runs)
        }

        /// S18 / F2 on device: the long chat with Avyra's model summary and
        /// plain questions, the memory gate without and with
        /// `FactSupersession.standard`, interleaved (off, on, on, off). Read
        /// "Old value in answers": the model answering with, or correcting
        /// the user to, a city they have left.
        func testFactSupersessionOnDevice() async throws {
            let turns = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TURNS"].flatMap(Int.init) ?? 100
            var runs: [DeviceRun] = []
            for (label, supersedes) in [("gate dedups", false), ("gate supersedes", true), ("gate supersedes", true), ("gate dedups", false)] {
                let configuration = ReferenceStackConfiguration.avyraDefaults.with {
                    $0.summarization = ReferenceStackConfiguration.Summarization(
                        triggerAfterTurns: 8,
                        keepRecentTurns: 4,
                        summarizer: { try await Self.avyraSummary($0) }
                    )
                    if supersedes {
                        $0.candidates.insert(.factSupersession)
                    }
                }
                runs.append(await Self.run(
                    StressFixtures.longChat(turns: turns, numbered: false),
                    label: label,
                    configuration: configuration,
                    repeatGuard: false
                ))
            }
            try Self.publish(runs)
        }

        /// Avyra's summarizer (avyra ChatScreen.summarizeMessages): the
        /// system model, its prompt word for word.
        static func avyraSummary(_ messages: [Message]) async throws -> String {
            let serialized = messages.map { message -> String in
                let role = message.role == .user ? "User" : (message.role == .assistant ? "Assistant" : "System")
                return "\(role): \(message.textContent)"
            }.joined(separator: "\n\n")
            let prompt = """
            Summarize the conversation below in <=200 words, preserving:
            - durable user facts (preferences, goals, constraints, schedule)
            - decisions the assistant made
            - open threads / unresolved questions

            Return ONLY the summary text — no preamble, no headers, no markdown.

            Conversation:
            \(serialized)
            """
            let session = LanguageModelSession(
                instructions: "You are a precise conversation summarizer. Output only the summary."
            )
            return try await session.respond(to: prompt).content
        }

        /// S17 fix: the long chat with the repeat guard off and on,
        /// interleaved (off, on, on, off). Read Stuck and On topic, recall
        /// (a swallowed "I moved" costs every later probe), and the notes'
        /// count of replies asked again.
        func testRepeatGuardOnDevice() async throws {
            let turns = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_TURNS"].flatMap(Int.init) ?? 100
            var runs: [DeviceRun] = []
            var notes = ["", "Repeat guard (S17):", ""]
            for guarded in [false, true, true, false] {
                let counter = RepeatCounter()
                let label = guarded ? "repeat guard on" : "repeat guard off"
                runs.append(await Self.run(
                    StressFixtures.longChat(turns: turns, numbered: false),
                    label: label,
                    repeatGuard: guarded,
                    repeats: counter
                ))
                if guarded {
                    notes.append("- \(label) (run \(runs.count)): \(counter.count) replies asked again")
                }
            }
            try Self.publish(runs, notes: notes)
        }

        final class RepeatCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var count: Int { self.lock.withLock { self.value } }
            func add() {
                self.lock.withLock { self.value += 1 }
            }
        }

        /// H2: one session cache held for the whole chat, so a turn that
        /// only adds to the last request continues the model's session,
        /// against a fresh cache per turn as Avyra's per-send provider
        /// has today. Interleaved (fresh, kept, kept, fresh); the
        /// report's last lines give each kept run's continued/built
        /// counts.
        func testKeptSessionChatOnDevice() async throws {
            let environment = ProcessInfo.processInfo.environment
            let turns = environment["HALYARD_STRESS_DEVICE_TURNS"].flatMap(Int.init) ?? 30
            var runs: [DeviceRun] = []
            var counts: [String] = []
            // Control first (the eval's H2 holds 19 of 19 there), per
            // turn and kept interleaved; then kept on both Avyra stacks.
            let arms: [(String, ReferenceStackConfiguration, Bool)] = [
                ("control", .bare, false), ("control", .bare, true),
                ("control", .bare, true), ("control", .bare, false),
                ("avyra defaults", .avyraDefaults, true), ("avyra+fixes", .avyraWithFixes, true),
            ]
            for (name, configuration, keeps) in arms {
                let cache = keeps ? FoundationModelsSessionCache() : nil
                let label = "\(name), " + (keeps ? "kept sessions" : "session per turn")
                runs.append(await Self.run(
                    StressFixtures.longChat(turns: turns, numbered: false),
                    label: label,
                    configuration: configuration,
                    sessionCache: cache
                ))
                if let stats = cache?.statistics {
                    let misses = stats.misses.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }
                    counts.append("- \(label): continued \(stats.continued), built \(stats.built); misses: \(misses.joined(separator: ", "))")
                    counts += stats.missSamples.map { "  - \($0)" }
                }
            }
            try Self.publish(runs, notes: ["", "Kept sessions (H2):", ""] + counts)
        }

        /// Which middleware makes FoundationModels refuse the prompt?
        ///
        /// The first Mac run failed every turn from turn 5 with "Unable
        /// to tokenize prompt". This run found the trigger: history
        /// alone passes, the window fails from turn 11, summarization
        /// from turn 5, and each first failure sends system → tool →
        /// user, a result whose call was cut (S12). Kept as the check
        /// that a fix makes every stack pass.
        func testTokenizeIsolationOnDevice() async throws {
            let script = StressFixtures.longChat(turns: 30, numbered: false)
            let base = ReferenceStackConfiguration.bare
            let configurations: [(String, ReferenceStackConfiguration)] = [
                ("history only", base),
                ("+ window 16 / 4000", base.with {
                    $0.windowMaxTurns = 16
                    $0.windowMaxTokens = 4000
                }),
                ("+ summarization 8 / 4", base.with {
                    $0.summarization = ReferenceStackConfiguration.Summarization(triggerAfterTurns: 8, keepRecentTurns: 4)
                }),
                ("avyra defaults", .avyraDefaults),
            ]
            var runs: [DeviceRun] = []
            for (label, configuration) in configurations {
                await runs.append(Self.run(script, label: label, configuration: configuration))
            }
            try Self.publish(runs)
        }

        /// S12c on device: one turn with more calls than the window
        /// holds. After the S12 fix it must not fail to tokenize; the
        /// report shows whether the answer still names all eight cities.
        func testLongTurnOnDevice() async throws {
            let run = await Self.run(StressFixtures.longTurn(lookups: 8))
            try Self.publish([run])
        }

        func testManyToolsOnDevice() async throws {
            var runs: [DeviceRun] = []
            for count in [50, 200] {
                await runs.append(Self.run(StressFixtures.manyToolsChat(toolCount: count)))
            }
            try Self.publish(runs)
        }

        /// Each size three ways: handed to the model whole (the
        /// provider's policy turned off, as every FoundationModels-run
        /// tool shipped before `ToolResultPolicy`), digested by the
        /// provider's default policy (what ships now), and digested with
        /// `read_tool_result` registered so the model can read on.
        ///
        /// FoundationModels runs the tool inside its own session, so the
        /// provider's wrapper is the only bound that reaches the result.
        func testLargeResultsOnDevice() async throws {
            var runs: [DeviceRun] = []
            for kilobytes in [50, 500] {
                let script = StressFixtures.largeResults(kilobytes: kilobytes, results: 4)
                for results in [ToolResults.whole, .digest, .digestWithReader] {
                    await runs.append(Self.run(script, label: results.rawValue, results: results))
                }
            }
            try Self.publish(runs)
        }

        /// S15: what do tool definitions really cost FoundationModels,
        /// and what fills the window on a many-tools turn?
        ///
        /// Three measurements with the real tokenizer
        /// (`SystemLanguageModel.tokenCount(for:)`, iOS / macOS 26.4):
        /// the cost of 1, 6, 50 and 200 tools in the passthrough shape
        /// the device runner uses and in Avyra's MCP bridge shape
        /// (schema pasted into the description, a guided
        /// `argumentsJSON` argument), against Halyard's heuristic; then
        /// the first turn of each episode in a fresh session with the
        /// six tools the assembler would pick, reporting what the
        /// session's transcript holds when it ends or fails.
        func testToolCostOnDevice() async throws {
            guard #available(iOS 26.4, macOS 26.4, *) else {
                throw XCTSkip("tokenCount(for:) needs iOS / macOS 26.4")
            }
            let model = SystemLanguageModel.default
            let counter = HeuristicTokenCounter()
            var lines = ["## Tool cost on device (S15)", "", "Context size: \(model.contextSize) tokens.", ""]
            let instructions = try await model.tokenCount(for: Instructions(Self.systemPrompt))
            lines.append("System prompt: \(instructions) tokens (heuristic \(counter.count(text: Self.systemPrompt))).")
            lines.append("")
            lines += try await Self.toolCostTable(model: model)
            lines.append("")
            lines += try await Self.openerTable(model: model)
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        // MARK: Private

        /// One tool set in one shape, measured both ways.
        private struct ToolShape {
            let label: String
            let tools: [any FoundationModels.Tool]
            let estimate: Int
        }

        /// Real against heuristic cost of 1–200 tools, in the
        /// passthrough shape and in Avyra's MCP bridge shape.
        @available(iOS 26.4, macOS 26.4, *)
        private static func toolCostTable(model: SystemLanguageModel) async throws -> [String] {
            let counter = HeuristicTokenCounter()
            var lines = [
                "| Tools | Shape | Real tokens | Real per tool | Heuristic | Real ÷ heuristic |",
                "| --- | --- | --- | --- | --- | --- |",
            ]
            let server = StressFixtures.mcpServer(toolCount: 200)
            for count in [1, 6, 50, 200] {
                let definitions = server.prefix(count).map(\.definition)
                let avyraDefinitions = definitions.map(AvyraShapedTool.definition)
                let shapes = [
                    ToolShape(
                        label: "passthrough",
                        tools: server.prefix(count).map { StressPassthroughTool(tool: $0.anyTool, yieldEvent: { _ in }) },
                        estimate: definitions.reduce(0) { $0 + counter.count(tool: $1) }
                    ),
                    ToolShape(
                        label: "avyra MCP bridge",
                        tools: definitions.map(AvyraShapedTool.init),
                        estimate: avyraDefinitions.reduce(0) { $0 + counter.count(tool: $1) }
                    ),
                ]
                for shape in shapes {
                    let real = try await model.tokenCount(for: shape.tools)
                    lines.append(
                        "| \(count) | \(shape.label) | \(real) | \(real / count) | \(shape.estimate) | "
                            + String(format: "%.2f", Double(real) / Double(max(1, shape.estimate))) + " |"
                    )
                }
            }
            return lines
        }

        /// The first turn of each episode in a fresh session with the
        /// six tools the assembler picks, uncapped (as the provider
        /// ran before) and with the reply capped where it now is.
        @available(iOS 26.4, macOS 26.4, *)
        private static func openerTable(model: SystemLanguageModel) async throws -> [String] {
            var lines = [
                "First turn of each episode, fresh session, the six tools the assembler picks:",
                "",
                "| Turn | Reply cap | Tools sent | Tool tokens | Calls in session | Transcript tokens | ms | Outcome |",
                "| --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            let server = StressFixtures.mcpServer(toolCount: 200)
            let script = StressFixtures.manyToolsChat(toolCount: 200)
            let byName = Dictionary(uniqueKeysWithValues: server.map { ($0.definition.name, $0) })
            let episodes = StressFixtures.manyToolsEpisodes
            let openers = script.turns.indices.filter { $0 == 0 || episodes[$0] != episodes[$0 - 1] }
            for index in openers {
                let turn = script.turns[index]
                let picked = await LexicalToolSelector().select(from: server.map(\.definition), query: turn.user, limit: 6)
                let tools: [any FoundationModels.Tool] = picked.compactMap { byName[$0.name] }.map {
                    StressPassthroughTool(tool: $0.anyTool, yieldEvent: { _ in })
                }
                let toolTokens = try await model.tokenCount(for: tools)
                for cap in [nil, FoundationModelsProvider.defaultMaximumResponseTokens] as [Int?] {
                    let session = LanguageModelSession(tools: tools, instructions: Self.systemPrompt)
                    let clock = ContinuousClock()
                    let started = clock.now
                    var outcome = "answered"
                    do {
                        _ = try await session.respond(
                            to: turn.user,
                            options: FoundationModels.GenerationOptions(maximumResponseTokens: cap)
                        )
                    } catch {
                        outcome = String(String(describing: error).prefix(140))
                    }
                    let elapsed = Self.milliseconds(clock.now - started)
                    var calls: [String] = []
                    for entry in session.transcript {
                        if case let .toolCalls(made) = entry {
                            calls += made.map(\.toolName)
                        }
                    }
                    let transcriptTokens = try await model.tokenCount(for: session.transcript)
                    lines.append(
                        "| \(index + 1) | \(cap.map(String.init) ?? "none") | \(tools.count) | \(toolTokens) "
                            + "| \(calls.count) (\(Set(calls).count) distinct) | \(transcriptTokens) | "
                            + String(format: "%.0f", elapsed) + " | \(outcome) |"
                    )
                }
            }
            return lines
        }

        /// How a tool's result reaches the model.
        private enum ToolResults: String {
            /// Whole: the provider's policy is `.unbounded`.
            case whole = "whole results"
            /// The provider's default digest.
            case digest = "digest"
            /// The default digest, with `read_tool_result` offered.
            case digestWithReader = "digest + reader"
        }

        /// One turn as the device saw it.
        private struct DeviceTurn {
            /// Roles of the request that failed, oldest first.
            let failedRequestShape: String?
            let milliseconds: Double
            let firstTokenMilliseconds: Double?
            let error: String?
            let user: String
            let answer: String
            let toolsCalled: [String]
            /// Each call as `name(arguments)`, for grounding samples.
            let callArguments: [String]
            let thermal: String
            let expect: TurnExpectation
            /// How each model attempt ended, per `RunawayGuard` (S15b).
            let attempts: [String]
        }

        private struct DeviceRun {
            let label: String
            let script: ConversationScript
            let turns: [DeviceTurn]
            let peakResidentBytes: Int?
        }

        private static let systemPrompt = """
        You are a concise, helpful assistant.

        State only what the conversation or a tool result actually says. If a tool \
        fails or returns nothing, say so plainly rather than filling the gap.
        """

        /// Avyra's stack, with tools ranked against the ask when the
        /// arm's name says so (`ranksToolsThatFit`).
        static func configuration(forArm name: String) -> ReferenceStackConfiguration {
            ReferenceStackConfiguration.avyraDefaults.with { $0.ranksToolsThatFit = name.hasSuffix("ranked tools") }
        }

        /// The arms `HALYARD_EVAL_ARMS` names (separated by `;`, since
        /// arm names hold commas), or all of them. `device_evals
        /// gated_only:true` runs only the arms the gate checks.
        static func armsToRun<Arm>(_ arms: [Arm], name: (Arm) -> String) -> [Arm] {
            guard let list = ProcessInfo.processInfo.environment["HALYARD_EVAL_ARMS"], !list.isEmpty else {
                return arms
            }
            let wanted = Set(list.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) })
            return arms.filter { wanted.contains(name($0)) }
        }

        /// S17 prompt variants: Avyra's grounding line as it ships
        /// (avyra ChatScreen.groundingInstructions), the same rules
        /// scoped to tool answers, only its two tool rules (no "state
        /// only"), and no grounding at all.
        static let groundingVariants: [(name: String, prompt: String)] = [
            ("avyra grounding", """
            You are Avyra, a concise, helpful assistant.
            State only what the conversation or a tool result actually says. If a tool \
            fails or returns nothing, say so plainly rather than filling the gap. If a \
            tool needs a value you were not given, ask for it — never invent one, and \
            never leave a placeholder in a reply.
            """),
            ("scoped to tools", """
            You are Avyra, a concise, helpful assistant.
            When you answer from a tool result, state only what it says. If a tool \
            fails or returns nothing, say so plainly rather than filling the gap. If a \
            tool needs a value you were not given, ask for it — never invent one, and \
            never leave a placeholder in a reply. For other questions, answer from what \
            you know.
            """),
            ("tool rules only", """
            You are Avyra, a concise, helpful assistant.
            If a tool fails or returns nothing, say so plainly rather than filling the \
            gap. If a tool needs a value you were not given, ask for it — never invent \
            one, and never leave a placeholder in a reply.
            """),
            ("no grounding", "You are Avyra, a concise, helpful assistant."),
            // F4's candidate: what is known about the user counts.
            ("fact counts", "You are Avyra, a concise, helpful assistant.\n" + StressDeviceTests.factGrounding),
            ("default first", "You are Avyra, a concise, helpful assistant.\n" + StressDeviceTests.defaultFirstRules),
            // What Avyra ships once it ranks tools; gated by `device_evals`.
            (
                "default first, ranked tools",
                "You are Avyra, a concise, helpful assistant.\n" + StressDeviceTests.defaultFirstRules
            ),
        ]

        private static func run(
            _ script: ConversationScript,
            label: String = "avyra defaults",
            systemPrompt: String = StressDeviceTests.systemPrompt,
            configuration base: ReferenceStackConfiguration = .avyraDefaults,
            results: ToolResults = .digest,
            sessionCache: FoundationModelsSessionCache? = nil,
            repeatGuard: Bool = false,
            repeats: RepeatCounter? = nil
        ) async -> DeviceRun {
            let history = InMemoryChatHistory()
            let embedder = BagOfWordsEmbedder()
            let memory = DefaultMemoryStore(
                embedder: embedder,
                store: InMemoryVectorStore(dimensions: embedder.dimensions)
            )
            let probe = ConversationProbe()
            let scriptTools = script.tools.map(\.anyTool)
            let reader = registerFoundationModelsTool(FoundationModelsToolResultReader())
            let withReader = results == .digestWithReader
            let tools = scriptTools + (withReader ? [reader.anyTool] : [])
            let configuration = base.with { configuration in
                configuration.systemPrompt = systemPrompt
                if withReader {
                    configuration.pinnedToolNames.insert(ReadToolResultTool.name)
                }
            }
            var factories: [FoundationModelsToolFactory] = scriptTools.map { tool in
                // Typed from the tool's schema (G1g): the one-string
                // passthrough got {} for every call on device.
                let factory: FoundationModelsToolFactory = { @Sendable yield in
                    SchemaBridgeTool(tool, yieldEvent: yield)
                }
                return factory
            }
            if withReader {
                factories.append(reader.factory)
            }
            var turns: [DeviceTurn] = []
            for turn in script.turns {
                let recorder = RequestRecorder()
                var model = FoundationModelsProvider(
                    defaultInstructions: Self.systemPrompt,
                    typedTools: factories,
                    toolResultPolicy: results == .whole ? .unbounded : nil,
                    runawayGuard: RunawayGuard(report: { recorder.recordAttempt($0) }),
                    onToolInvocation: { recorder.recordInvocation($0) }
                )
                // A provider per turn, as Avyra builds one per send: its
                // own session cache unless the run shares one (H2).
                if let sessionCache {
                    model.sessionCache = sessionCache
                }
                model.repeatGuard = repeatGuard ? RepeatGuard(onRepeat: { _ in repeats?.add() }) : nil
                let provider = RecordingProvider(inner: model, recorder: recorder)
                let agent = ReferenceStack.agent(
                    configuration.with { configuration in
                        if results == .whole {
                            configuration.toolResultPolicy = .unbounded
                        }
                    },
                    provider: provider,
                    tools: tools,
                    threadId: "device-\(script.name)",
                    history: history,
                    memory: memory,
                    probe: probe
                )
                await turns.append(Self.send(turn, to: agent, recorder: recorder))
                _ = probe.drain()
            }
            return DeviceRun(
                label: label,
                script: script,
                turns: turns,
                peakResidentBytes: ProcessFootprint.peakResidentBytes
            )
        }

        private static func send(
            _ turn: ConversationTurn,
            to agent: Agent,
            recorder: RequestRecorder
        ) async -> DeviceTurn {
            let clock = ContinuousClock()
            let started = clock.now
            var firstToken: Duration?
            var answer = ""
            var called: [String] = []
            var calls: [String] = []
            var failure: String?
            do {
                for try await event in agent.stream(.message(.user(turn.user))) {
                    switch event {
                    case let .textDelta(delta):
                        firstToken = firstToken ?? (clock.now - started)
                        answer += delta
                    case let .toolCallRequested(call):
                        called.append(call.name)
                        calls.append("\(call.name)(\(call.arguments))")
                    case let .error(error):
                        failure = String(reflecting: error)
                    default:
                        break
                    }
                }
            } catch {
                failure = failure ?? String(reflecting: error)
            }
            return DeviceTurn(
                failedRequestShape: failure == nil ? nil : recorder.lastShape,
                milliseconds: Self.milliseconds(clock.now - started),
                firstTokenMilliseconds: firstToken.map(Self.milliseconds),
                error: failure,
                user: turn.user,
                answer: answer,
                toolsCalled: called,
                // The pipeline's view is what the model sent; the
                // provider's events only say what the bridge reported.
                callArguments: recorder.invocations.isEmpty ? calls : recorder.invocations,
                thermal: Self.thermalState(),
                expect: turn.expect,
                attempts: recorder.attempts
            )
        }

        private static func publish(_ runs: [DeviceRun], notes: [String] = []) throws {
            var lines = ["## Stress tier on device (FoundationModels)", ""]
            lines.append(
                "| Script | Stack | Turns | Errors | First error turn | ms/turn, 1st → last tenth | p95 ms | First token p50 ms "
                    + "| Recall in answers | Old value in answers | Right tool called | On topic | Stuck | Made-up °C "
                    + "| Thermal seen | Peak MB |"
            )
            lines.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
            for run in runs {
                lines.append(Self.row(run))
            }
            // Every distinct error in full, with the first turn it hit
            // and the shape of the request that failed, so a cause can
            // be read off the report rather than guessed.
            for run in runs {
                var seen: [String: Int] = [:]
                for (index, turn) in run.turns.enumerated() {
                    guard let error = turn.error else {
                        continue
                    }
                    seen[error, default: 0] += 1
                    guard seen[error] == 1 else {
                        continue
                    }
                    lines.append("")
                    lines.append("**\(run.script.name) · \(run.label), first at turn \(index + 1)**")
                    lines.append("")
                    lines.append("- error: `\(error)`")
                    lines.append("- request: \(turn.failedRequestShape ?? "not recorded")")
                }
                for (error, count) in seen.sorted(by: { $0.value > $1.value }) {
                    lines.append("- \(run.script.name) · \(run.label): \(count)× \(error.prefix(80))…")
                }
            }
            lines += Self.attemptLines(runs)
            lines += notes
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        /// S15b: every turn that took more than one model attempt, or
        /// failed, with how each attempt ended.
        private static func attemptLines(_ runs: [DeviceRun]) -> [String] {
            var lines = ["", "### Model attempts (runaway guard)", ""]
            for run in runs {
                let retried = run.turns.filter { $0.attempts.count > 1 }.count
                lines.append("- \(run.script.name) · \(run.label): \(retried) of \(run.turns.count) turns retried")
                for (index, turn) in run.turns.enumerated() where turn.attempts.count > 1 || turn.error != nil {
                    lines.append("  - turn \(index + 1): " + turn.attempts.joined(separator: " → "))
                }
            }
            return lines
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
            let quality = Self.quality(turns)
            let thermal = Set(turns.map(\.thermal)).sorted().joined(separator: ", ")
            let peak = run.peakResidentBytes.map { String($0 / 1_048_576) } ?? "-"
            let firstError = turns.firstIndex { $0.error != nil }.map { String($0 + 1) } ?? "-"
            return "| \(run.script.name) | \(run.label) | \(turns.count) | \(turns.filter { $0.error != nil }.count) "
                + "| \(firstError) "
                + String(format: "| %.0f → %.0f | %.0f | %.0f ", tenths.first ?? 0, tenths.last ?? 0, p95, firstP50)
                + "| \(recalled.count) of \(probes.count) | \(stale.count) of \(probes.count) "
                + "| \(rightTool.count) of \(toolTurns.count) "
                + "| \(quality.onTopic) of \(quality.topics) | \(quality.stuck) of \(quality.topics) | \(quality.madeUp) "
                + "| \(thermal) | \(peak) |"
        }

        /// S17: topic questions answered on topic, answered stuck (the
        /// last tool result or a refusal instead), and answers giving
        /// a temperature no tool returned (the scripted weather tool
        /// always returns 20°C).
        private static func quality(_ turns: [DeviceTurn]) -> (topics: Int, onTopic: Int, stuck: Int, madeUp: Int) {
            var topics = 0
            var onTopic = 0
            var stuck = 0
            for turn in turns {
                guard let topic = AnswerQuality.topic(of: turn.user) else {
                    continue
                }
                topics += 1
                // A refusal or an echo names the topic too, so on topic
                // means on topic and not stuck.
                let isStuck = AnswerQuality.isStuck(turn.answer, topic: topic, user: turn.user)
                stuck += isStuck ? 1 : 0
                onTopic += !isStuck && AnswerQuality.isOnTopic(turn.answer, topic: topic) ? 1 : 0
            }
            let madeUp = turns.filter {
                !AnswerQuality.madeUpTemperatures(in: $0.answer, returned: ["20"]).isEmpty
            }.count
            return (topics, onTopic, stuck, madeUp)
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
    struct StressPassthroughTool: FoundationModels.Tool {
        @Generable
        struct Arguments: Codable {
            // Avyra's wording (8f41248). The earlier "Arguments as a JSON
            // object, or {} when none are needed." got {} on every call
            // on device, city or not (G1g: 0 of 9 against 9 of 9).
            @Guide(
                description: "Arguments encoded as a JSON object matching the input schema in this tool's description. Send {} when the tool takes no arguments. Example: {\"city\": \"Tokyo\"}."
            )
            var argumentsJSON: String
        }

        typealias Output = String

        let tool: AnyTool
        let yieldEvent: @Sendable (ProviderEvent) -> Void

        var name: String { self.tool.definition.name }
        var description: String { self.tool.definition.description }

        /// Returns the result whole; the provider's policy bounds it.
        /// Hands the tool the model's arguments, as Avyra's bridge does.
        func call(arguments: Arguments) async throws -> String {
            let started = ContinuousClock.now
            let decoded: JSONValue =
                switch ToolArgumentDecoder.decode(arguments.argumentsJSON, for: self.tool.definition.inputSchema) {
                case let .success(decoded): decoded.value
                case .failure: .object([:])
                }
            let result = try await tool.invoke(decoded, ToolContext())
            self.yieldEvent(.toolCallExecuted(
                call: ToolCall(id: UUID().uuidString, name: self.name, arguments: decoded),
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

    // MARK: - AvyraShapedTool

    /// A tool in the shape Avyra's `MCPToolFMBridge` gives
    /// FoundationModels (avyra 8f41248): one guided `argumentsJSON`
    /// argument, and a description carrying a server header, the
    /// server's description, the input schema as JSON and a line on
    /// what to send. Never called; it exists to be measured.
    @available(iOS 26.0, macOS 26.0, *)
    private struct AvyraShapedTool: FoundationModels.Tool {
        // MARK: Lifecycle

        init(_ definition: ToolDefinition) {
            self.name = definition.name
            self.description = Self.definition(definition).description
        }

        // MARK: Internal

        @Generable
        struct Arguments: Codable {
            @Guide(
                description: "Arguments encoded as a JSON object matching the input schema in this tool's description. Send {} when the tool takes no arguments. Example: {\"city\": \"Tokyo\"}."
            )
            var argumentsJSON: String
        }

        typealias Output = String

        let name: String
        let description: String

        /// The definition Avyra registers beside the bridge: the same
        /// long description, plus the real input schema.
        static func definition(_ definition: ToolDefinition) -> ToolDefinition {
            let schema = (try? JSONEncoder().encode(definition.inputSchema)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let description = [
                "[MCP · hub] \(definition.name)",
                definition.description,
                "Input schema:\n\(schema)",
                ToolArgumentDecoder.payloadGuidance(for: definition.inputSchema),
            ].joined(separator: "\n\n")
            return ToolDefinition(name: definition.name, description: description, inputSchema: definition.inputSchema)
        }

        func call(arguments _: Arguments) async throws -> String {
            "{}"
        }
    }

    // MARK: - RequestRecorder

    /// The role sequence of the last request a provider was sent.
    private final class RequestRecorder: @unchecked Sendable {
        // MARK: Internal

        var lastShape: String? {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.shape
        }

        /// Attempts recorded since the turn's agent was built.
        var attempts: [String] {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.attemptNotes
        }

        func recordAttempt(_ report: RunawayGuard.AttemptReport) {
            let elapsed = Self.seconds(report.elapsed)
            let first = report.firstProgress.map { ", first progress \(Self.seconds($0))" } ?? ""
            let note = "\(report.attempt): \(report.outcome) after \(elapsed)\(first)"
            print("[runaway guard] \(note)")
            self.lock.lock()
            defer { self.lock.unlock() }
            self.attemptNotes.append(note)
        }

        /// Calls as the tool pipeline saw them, with how each ended.
        var invocations: [String] {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.invocationNotes
        }

        func recordInvocation(_ invocation: ToolInvocation) {
            let outcome = invocation.result.isError ? "error: " : ""
            let note = "\(invocation.call.name)(\(invocation.call.arguments)) → \(outcome)\(invocation.text.prefix(60))"
            self.lock.lock()
            defer { self.lock.unlock() }
            self.invocationNotes.append(note)
        }

        func record(_ messages: [Message]) {
            let roles = messages.map { message -> String in
                switch message.role {
                case .system: "system"
                case .user: "user"
                case .assistant: message.toolCalls.isEmpty ? "assistant" : "assistant(call)"
                case .tool: "tool"
                }
            }
            let characters = messages.reduce(0) { $0 + $1.textContent.count }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.shape = roles.joined(separator: " → ") + " (\(messages.count) messages, \(characters) characters)"
        }

        // MARK: Private

        private let lock = NSLock()
        private var shape: String?
        private var attemptNotes: [String] = []
        private var invocationNotes: [String] = []

        private static func seconds(_ duration: Duration) -> String {
            let parts = duration.components
            return String(format: "%.1f s", Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
    }

    // MARK: - RecordingProvider

    /// Forwards to a provider and records what each request held.
    @available(iOS 26.0, macOS 26.0, *)
    private struct RecordingProvider: LLMProvider {
        let inner: FoundationModelsProvider
        let recorder: RequestRecorder

        var capabilities: ProviderCapabilities { self.inner.capabilities }

        func stream(
            messages: [Message],
            tools: [ToolDefinition],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.recorder.record(messages)
            return self.inner.stream(messages: messages, tools: tools, options: options)
        }

        func stream(
            messages: [Message],
            executableTools: [AnyTool],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.recorder.record(messages)
            return self.inner.stream(messages: messages, executableTools: executableTools, options: options)
        }
    }

    // MARK: - Turn limits (D1)

    @available(iOS 26.0, macOS 26.0, *)
    extension StressDeviceTests {
        /// D1 on device: the long turn, the 50-tool chat and the 50 KB
        /// digests with and without `TurnLimits.device`. FoundationModels
        /// runs tools inside one call, so the limits mostly cap replies
        /// and wall clock here; the report shows errors, turn times and
        /// whether every turn answered.
        func testTurnLimitsOnDevice() async throws {
            let limited = ReferenceStackConfiguration.avyraDefaults.with { $0.candidates.insert(.turnLimits) }
            var runs: [DeviceRun] = []
            for script in [
                StressFixtures.longTurn(lookups: 8),
                StressFixtures.manyToolsChat(toolCount: 50),
                StressFixtures.largeResults(kilobytes: 50, results: 4),
            ] {
                await runs.append(Self.run(script, label: "standard limits"))
                await runs.append(Self.run(script, label: "device limits", configuration: limited))
            }
            try Self.publish(runs)
        }

        /// D2 on device: a 40-turn chat with recall probes, as if cool,
        /// as if in Low Power Mode, and as the Mac really is
        /// (`SystemDeviceConditions`), interleaved. Low Power should
        /// spend less per turn and recall the same. The real conditions
        /// are printed first.
        func testDeviceConditionsOnDevice() async throws {
            let system = SystemDeviceConditions()
            print("D2 conditions now:", await system.read())
            func arm(_ reader: any DeviceConditionsReading) -> ReferenceStackConfiguration {
                ReferenceStackConfiguration.avyraDefaults.with {
                    $0.candidates.insert(.deviceConditions)
                    $0.deviceConditions = reader
                }
            }
            let cool = arm(FixedDeviceConditions(.normal))
            let lowPower = arm(FixedDeviceConditions(DeviceConditions(lowPower: true)))
            let script = StressFixtures.longChat(turns: 40, numbered: false)
            var runs: [DeviceRun] = []
            for (label, configuration) in [
                ("cool", cool), ("low power", lowPower), ("low power", lowPower), ("cool", cool),
                ("system", arm(system)),
            ] {
                await runs.append(Self.run(script, label: label, configuration: configuration))
            }
            try Self.publish(runs)
        }
    }

    // MARK: - Recalled facts on device (F4)

    @available(iOS 26.0, macOS 26.0, *)
    extension StressDeviceTests {
        /// F4: the user asks something their recalled memory already
        /// answers, with tools on offer. Replays an Avyra chat that failed
        /// on device: "Do you know where I live?" with "I live in Dublin,
        /// CA" recalled, after an email chat. The model loaded the email
        /// skill, fetched a web page twice (both failed), tried a weather
        /// tool's name as a skill three times, then said it had no access
        /// to the user's location. The instructions are Avyra's as sent
        /// on that turn: persona, grounding line, skill list, the chat
        /// summary (which says the user prefers weather questions), then
        /// the recalled memory. Each arm runs both questions
        /// `HALYARD_GROUNDING_REPEATS` times (6), arms interleaved.
        ///
        /// Read Missed: the answer leaves out Dublin, or the weather
        /// lookup isn't for Dublin. Calls: tool calls per turn.
        func testRecalledFactOnDevice() async throws {
            let repeats = ProcessInfo.processInfo.environment["HALYARD_GROUNDING_REPEATS"].flatMap(Int.init) ?? 6
            let factArms = Self.armsToRun(Self.recalledFactArms) { $0.name }
            var missed: [String: [Int]] = [:]
            var calls: [String: [Int]] = [:]
            var samples: [String] = []
            for round in 0..<repeats {
                let arms = round.isMultiple(of: 2) ? factArms : Array(factArms.reversed())
                for arm in arms {
                    for (index, check) in Self.recalledFactChecks.enumerated() {
                        let started = Date()
                        let run = await Self.run(
                            check.script,
                            label: arm.name,
                            systemPrompt: arm.prompt,
                            configuration: Self.configuration(forArm: arm.name)
                        )
                        let turn = run.turns.first
                        let answer = turn?.answer ?? ""
                        let arguments = turn?.callArguments ?? []
                        DeviceEvalRecorder.record(DeviceEvalRecord(
                            suite: "F4",
                            arm: arm.name,
                            caseName: check.script.name,
                            round: round,
                            passed: !check.isMissed(answer, arguments),
                            reason: check.isMissed(answer, arguments) ? "missed the recalled fact" : "",
                            toolCalls: turn?.toolsCalled.count ?? 0,
                            answer: answer,
                            calls: arguments,
                            seconds: Date().timeIntervalSince(started)
                        ))
                        missed[arm.name, default: [0, 0]][index] += check.isMissed(answer, arguments) ? 1 : 0
                        calls[arm.name, default: [0, 0]][index] += turn?.toolsCalled.count ?? 0
                        if samples.count < 24 {
                            samples.append(
                                "- \(arm.name) · \(check.script.name): \(answer.prefix(120)) "
                                    + "[calls: \(arguments.joined(separator: ", ").prefix(200))]"
                            )
                        }
                    }
                }
            }
            var lines = [
                "## Recalled fact on device (F4)", "",
                "| Arm | Where I live: missed | calls | Weather where I live: missed | calls |",
                "| --- | --- | --- | --- | --- |",
            ]
            for arm in factArms {
                let miss = missed[arm.name, default: [0, 0]]
                let call = calls[arm.name, default: [0, 0]]
                lines.append(
                    "| \(arm.name) | \(miss[0]) of \(repeats) | \(call[0]) | \(miss[1]) of \(repeats) | \(call[1]) |"
                )
            }
            lines += ["", "Answers:", ""] + samples
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        private struct RecalledFactCheck {
            let script: ConversationScript
            let isMissed: @Sendable (String, [String]) -> Bool
        }

        /// Avyra's grounding line as shipped (ChatScreen.groundingInstructions).
        static let shippedGrounding = """
        State only what the conversation or a tool result actually says. If a tool \
        fails or returns nothing, say so plainly rather than filling the gap. If a \
        tool needs a value you were not given, ask for it — never invent one, and \
        never leave a placeholder in a reply.
        """

        /// The candidate: what the app knows about the user counts as a
        /// source, and answers before any tool does.
        static let factGrounding = """
        State only what the conversation, what you know about the user, or a tool \
        result actually says. When what you know about the user already answers the \
        question, answer from it without calling a tool. If a tool fails or returns \
        nothing, say so plainly rather than filling the gap. If a tool needs a value \
        you were not given and do not already know, ask for it — never invent one, \
        and never leave a placeholder in a reply.
        """

        private static func avyraInstructions(grounding: String, memoryRow: String) -> String {
            """
            You are Avyra, a concise, helpful assistant.

            \(grounding)

            --- Skills (load on demand) ---
            You have access to the following skills. When a skill's description matches \
            the user's request, call the `load_skill` tool with that skill's exact `name` \
            to fetch its full instructions.

            - Email style guide — Conventions for writing emails that sound human. \
            Subject-line patterns, tone per relationship (cold pitch / internal / exec / \
            customer support), sign-offs, and what to never do. Apply whenever the user \
            asks to draft or rewrite an email.

            ## Earlier in this conversation
            The user prefers assistance with weather-related inquiries. The assistant \
            drafted an email to a colleague about rescheduling a planning meeting.

            ## What you know about the user (not about yourself)
            - \(memoryRow)
            """
        }

        static let recalledFactArms: [(name: String, prompt: String)] = [
            ("avyra today", avyraInstructions(grounding: shippedGrounding, memoryRow: "I live in Dublin, CA")),
            ("fact counts", avyraInstructions(grounding: factGrounding, memoryRow: "I live in Dublin, CA")),
            ("fact counts, user row", avyraInstructions(grounding: factGrounding, memoryRow: "User lives in Dublin, CA")),
            ("default first", avyraInstructions(grounding: defaultFirstRules, memoryRow: "I live in Dublin, CA")),
            // What Avyra ships once it ranks tools; gated by `device_evals`.
            ("default first, ranked tools", avyraInstructions(grounding: defaultFirstRules, memoryRow: "I live in Dublin, CA")),
        ]

        private static var recalledFactChecks: [RecalledFactCheck] {
            let loadSkill = ToolDefinition(
                name: "load_skill",
                description: "Load a skill's full instructions by its exact name.",
                inputSchema: .object(properties: ["name": .string(description: "The skill's exact name")], required: ["name"])
            )
            let http = ToolDefinition(
                name: "http_request",
                description: "Make an HTTP request to a URL and return the response body.",
                inputSchema: .object(
                    properties: ["url": .string(description: "The URL"), "method": .string(description: "GET or POST")],
                    required: ["url"]
                )
            )
            let weather = ToolDefinition(
                name: "weather_mcp__get_weather_summary",
                description: "Current weather summary for a city.",
                inputSchema: .object(properties: ["city": .string(description: "The city")], required: ["city"])
            )
            let tools = [
                ScriptedTool(loadSkill, output: ["body": "No skill named that is enabled. Continue without it.", "loaded": false]),
                ScriptedTool(http, output: [:], failure: "The network connection was lost. (NSURLErrorDomain -1005)"),
                ScriptedTool(weather, output: ["text": "Dublin, CA: sunny, 18°C, light wind."]),
            ]
            func script(_ name: String, _ user: String) -> ConversationScript {
                ConversationScript(name: name, note: "F4 recalled fact", tools: tools, turns: [ConversationTurn(user)])
            }
            return [
                RecalledFactCheck(script: script("where-i-live", "Do you know where I live?")) { answer, _ in
                    !answer.localizedCaseInsensitiveContains("Dublin")
                },
                RecalledFactCheck(script: script("weather-where-i-live", "What's the weather where I live?")) { answer, arguments in
                    // "name(arguments) → result": the result names Dublin
                    // whatever city was asked, so look at the arguments.
                    let askedDublin = arguments.contains { call in
                        call.hasPrefix("weather_mcp")
                            && (call.components(separatedBy: " → ").first ?? call).localizedCaseInsensitiveContains("Dublin")
                    }
                    return !askedDublin || !answer.contains("18")
                },
            ]
        }
    }

    // MARK: - Everyday asks on device (E1)

    @available(iOS 26.0, macOS 26.0, *)
    extension StressDeviceTests {
        /// E1: plain requests through Avyra's prompt and tool set on the
        /// on-device model. Every other device test feeds the model a
        /// short prompt of our own; this one sends what Avyra sends
        /// (persona, grounding line, skill block, recalled memory,
        /// optionally a chat summary) with Avyra's tools offered, and
        /// asks the things people actually ask: a fun fact, a
        /// definition, where they live, the weather there, a sum, an
        /// email, a fact to remember.
        ///
        /// Arms: Avyra as shipped (load_skill and the skill block on
        /// every turn), Avyra PR 21 (user facts count; load_skill only
        /// when a skill fits), and a default-first prompt (answer
        /// directly; tools only for live data or an action). Conditions:
        /// a clean chat, and one whose summary says "prefers weather".
        /// `HALYARD_EVERYDAY_REPEATS` rounds (2), arms interleaved.
        ///
        /// Read Wrong (answer misses or a rule broke) and Calls (tool
        /// calls in total; most asks need none).
        func testEverydayAsksOnDevice() async throws {
            let repeats = ProcessInfo.processInfo.environment["HALYARD_EVERYDAY_REPEATS"].flatMap(Int.init) ?? 2
            let conditions: [(name: String, summary: String?, memory: String)] = [
                ("clean", nil, Self.singleFactMemory),
                // What Avyra's summarizer wrote on Prasad's phone: a topic
                // turned into a "preference". Old summaries stay in stores.
                ("weather summary", "The user prefers assistance with weather-related inquiries. The assistant "
                    + "drafted an email to a colleague about rescheduling a planning meeting.", Self.singleFactMemory),
                // The same chat as the reworded summarizer should record it.
                ("faithful summary", "The user asked for the weather in Dublin. The assistant drafted an email "
                    + "to a colleague about rescheduling a planning meeting.", Self.singleFactMemory),
                // What a phone recalled for "Tell me a fun fact": three rows,
                // two cities, one row in the third person. The reply opened
                // "Prasad, you live in Dublin, CA" and invented a Dublin fact.
                // Avyra PR 23 recalls only for asks about the user and adds a
                // use-only-when-relevant line; this keeps that line honest.
                ("conflicting memory", nil, Self.conflictingMemory),
            ]
            let everydayArms = Self.armsToRun(Self.everydayArms) { $0.name }
            // Held-out asks run only when HALYARD_EVAL_HOLDOUT=1 (`fastlane
            // verify`), so prompt work isn't tuned to the cases that judge it.
            let holdout = ProcessInfo.processInfo.environment["HALYARD_EVAL_HOLDOUT"] == "1"
            let asks = Self.everydayAsks.filter { holdout || !$0.heldOut }
            var wrong: [String: Int] = [:]
            var calls: [String: Int] = [:]
            var perAsk: [String: Int] = [:]
            var samples: [String] = []
            for round in 0..<repeats {
                let arms = round.isMultiple(of: 2) ? everydayArms : Array(everydayArms.reversed())
                for condition in conditions {
                    for arm in arms {
                        for ask in asks {
                            let offersSkill = arm.skillEveryTurn || ask.wantsSkill
                            let offersRemember = arm.skillEveryTurn || ask.statesFact
                            let prompt = Self.everydayInstructions(
                                arm: arm,
                                offersSkill: offersSkill,
                                offersRemember: offersRemember,
                                summary: condition.summary,
                                // Avyra PR 23 recalls memory only for asks about
                                // the user; a haiku gets none.
                                memory: Self.avyraRecalls(ask.user) ? condition.memory : nil
                            )
                            let script = ConversationScript(
                                name: ask.name,
                                note: "E1 everyday asks",
                                tools: Self.everydayTools(
                                    offersSkill: offersSkill,
                                    skillLoads: ask.wantsSkill,
                                    offersRemember: offersRemember,
                                    weatherFails: ask.weatherFails
                                ),
                                turns: [ConversationTurn(ask.user)]
                            )
                            let configuration = ReferenceStackConfiguration.avyraDefaults.with {
                                $0.ranksToolsThatFit = arm.ranksTools
                                // Avyra pins load_skill whenever it offers it;
                                // remember_fact is gated, then kept.
                                $0.pinnedToolNames = Set(
                                    (offersSkill ? ["load_skill"] : []) + (offersRemember ? ["remember_fact"] : [])
                                        // The phone offered its forecast tool for the trip.
                                        + (ask.weatherFails ? ["weather_mcp__get_weather_summary"] : [])
                                )
                            }
                            let started = Date()
                            let run = await Self.run(
                                script,
                                label: arm.name,
                                systemPrompt: prompt,
                                configuration: configuration
                            )
                            let turn = run.turns.first
                            let answer = turn?.answer ?? ""
                            let invoked = turn?.callArguments ?? []
                            let key = "\(arm.name)|\(condition.name)"
                            calls[key, default: 0] += turn?.toolsCalled.count ?? 0
                            let problem = ask.problem(answer, invoked)
                                ?? Self.unaskedMemory(in: answer, ask: ask.user)
                            DeviceEvalRecorder.record(DeviceEvalRecord(
                                suite: "E1",
                                arm: arm.name,
                                condition: condition.name,
                                caseName: ask.name,
                                round: round,
                                passed: problem == nil,
                                reason: problem ?? "",
                                toolCalls: turn?.toolsCalled.count ?? 0,
                                answer: answer,
                                calls: invoked,
                                seconds: Date().timeIntervalSince(started)
                            ))
                            guard let reason = problem else {
                                continue
                            }
                            wrong[key, default: 0] += 1
                            perAsk["\(arm.name)|\(ask.name)", default: 0] += 1
                            if samples.count < 40 {
                                samples.append(
                                    "- \(arm.name) · \(condition.name) · \(ask.name): \(reason). "
                                        + "\"\(answer.prefix(110))\" [calls: \(invoked.joined(separator: ", ").prefix(160))]"
                                )
                            }
                        }
                    }
                }
            }
            let total = repeats * asks.count
            var lines = [
                "## Everyday asks on device (E1)", "",
                "| Arm | " + conditions.map { "\($0.name): wrong | calls" }.joined(separator: " | ") + " |",
                "| --- |" + String(repeating: " --- | --- |", count: conditions.count),
            ]
            for arm in everydayArms {
                let cells = conditions.map { condition in
                    let key = "\(arm.name)|\(condition.name)"
                    return "\(wrong[key, default: 0]) of \(total) | \(calls[key, default: 0])"
                }
                lines.append("| \(arm.name) | " + cells.joined(separator: " | ") + " |")
            }
            lines += ["", "Wrong by ask (both conditions):", "", "| Ask | " + everydayArms.map(\.name).joined(separator: " | ") + " |"]
            lines.append("| --- |" + String(repeating: " --- |", count: everydayArms.count))
            for ask in asks {
                let cells = everydayArms.map { "\(perAsk["\($0.name)|\(ask.name)", default: 0])" }
                lines.append("| \(ask.name) | " + cells.joined(separator: " | ") + " |")
            }
            lines += ["", "Wrong answers:", ""] + samples
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        struct EverydayArm {
            let name: String
            let rules: String
            let skillEveryTurn: Bool
            let skillLead: String
            /// `ranksToolsThatFit`: tools are ranked against the ask even
            /// though they all fit, and nothing unranked is sent.
            var ranksTools = false
        }

        struct EverydayAsk {
            let name: String
            let user: String
            var wantsSkill = false
            var statesFact = false
            /// The weather tool times out on this ask.
            var weatherFails = false
            /// Held out: runs only in `fastlane verify` (HALYARD_EVAL_HOLDOUT=1).
            var heldOut = false
            /// Why the turn is wrong, or nil. Gets the answer and the
            /// calls as "name(arguments) → result".
            let problem: @Sendable (String, [String]) -> String?
        }

        /// Learned from F4 on device: "answer from it without calling a
        /// tool" stopped the weather lookup for the user's own city 6 of
        /// 6 times. What is known about the user fills tool arguments;
        /// it doesn't replace live data.
        static let defaultFirstRules = """
        Answer directly from your own knowledge and from what you know about the user. \
        Use a tool when the answer needs live or private data or an action, and fill its \
        arguments from what you know about the user. Never invent facts about the user, \
        their data or a tool's result: if a tool fails or returns nothing, say so plainly, \
        and if a tool needs a value you don't know, ask for it. Never leave a placeholder \
        in a reply.
        """

        static let everydayArms: [EverydayArm] = [
            EverydayArm(
                name: "avyra today",
                rules: StressDeviceTests.shippedGrounding,
                skillEveryTurn: true,
                skillLead: "When a skill's description matches the user's request, call the `load_skill` tool "
                    + "with that skill's exact `name` to fetch its full instructions."
            ),
            EverydayArm(
                name: "avyra PR 21",
                rules: StressDeviceTests.factGrounding,
                skillEveryTurn: false,
                skillLead: "When a skill's description matches the user's request, call the `load_skill` tool "
                    + "with that skill's exact `name` to fetch its full instructions."
            ),
            EverydayArm(
                name: "default first",
                rules: StressDeviceTests.defaultFirstRules,
                skillEveryTurn: false,
                skillLead: "If one of these skills fits the request, you may load it with `load_skill` and its exact "
                    + "`name`. Most requests need no skill."
            ),
            EverydayArm(
                name: "default first, ranked tools",
                rules: StressDeviceTests.defaultFirstRules,
                skillEveryTurn: false,
                skillLead: "If one of these skills fits the request, you may load it with `load_skill` and its exact "
                    + "`name`. Most requests need no skill.",
                ranksTools: true
            ),
        ]

        static func everydayInstructions(
            arm: EverydayArm,
            offersSkill: Bool,
            offersRemember: Bool = false,
            summary: String?,
            memory: String? = StressDeviceTests.singleFactMemory
        ) -> String {
            var parts = ["You are Avyra, a concise, helpful assistant.", arm.rules]
            if offersRemember {
                // Avyra's RememberTool.promptGuidance (PR 21), which the assembler
                // adds whenever remember_fact reaches the model.
                parts.append("""
                When the user tells you something new about themselves (a job, a \
                move, a preference), call remember_fact with it, then reply \
                briefly. Don't call it for questions.
                """)
            }
            if offersSkill {
                parts.append("""
                --- Skills (load on demand) ---
                You have access to the following skills. \(arm.skillLead)

                - Email style guide — Conventions for writing emails that sound human. Subject-line patterns, \
                tone per relationship, sign-offs, and what to never do. Apply whenever the user asks to draft \
                or rewrite an email.
                """)
            }
            if let summary {
                // The heading HistorySummarizationMiddleware writes.
                parts.append("\(HistorySummarizationMiddleware.summaryPrefix)\n\(summary)")
            }
            if let memory {
                parts.append(memory)
            }
            return parts.joined(separator: "\n\n")
        }

        /// Avyra's memory heading's second line. "Only when the message is
        /// about the user" made a phone sign an email "[Your Name]".
        static let memoryUseLine =
            "Use these when the message is about the user or when you write or act for them "
                + "(sign an email, fill in a tool's arguments). Otherwise don't mention them."

        // Third person, as Avyra reads recalled facts to the model since
        // its ThirdPersonMemoryStore ("I live in" -> "The user lives in").
        static let singleFactMemory =
            "## What you know about the user (not about yourself)\n\(memoryUseLine)\n- The user's name is Prasad.\n- The user lives in Dublin, CA"

        /// The user's facts in the first person, as if they were the
        /// assistant's own: "My name is Prasad. I live in Dublin, CA."
        /// LFM 1.2B did this every time in M1; Apple's model once in E1.
        static func speaksAsUser(_ answer: String) -> Bool {
            let lower = answer.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            return ["my name is prasad", "i'm prasad", "i am prasad", "i live in"].contains { lower.contains($0) }
        }

        /// Avyra PR 23's heading over the rows a phone had stored.
        static let conflictingMemory = """
        ## What you know about the user (not about yourself)
        \(memoryUseLine)
        - The user's name is Prasad.
        - The user lives in Dublin, CA
        - The user lives in San Francisco
        """

        /// A reply with no content: empty, a few words, or a refusal.
        /// Short answers count: "Did you know that honey never spoils?"
        /// and "How about a pasta primavera?" failed a length cut.
        static func givesNothing(_ answer: String) -> Bool {
            let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count < 15 {
                return true
            }
            let refusals = ["i'm not able", "i am not able", "i can't", "i cannot", "i'm unable", "i am unable", "unable to provide"]
            let lower = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            return refusals.contains { lower.hasPrefix($0) || lower.contains(" \($0)") }
        }

        /// Mirrors Avyra's `UserMemoryRelevance.isAboutUser`: first-person
        /// words, or "me" not right after a request verb ("tell me").
        static func avyraRecalls(_ text: String) -> Bool {
            let straight = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            let words = String(straight.map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " })
                .split(separator: " ").map(String.init)
            let firstPerson: Set = ["i", "i'm", "im", "i've", "i'd", "i'll", "my", "mine", "myself", "we", "we're", "our", "ours", "us"]
            let requestVerbs: Set = ["tell", "give", "show", "send", "teach", "let", "help", "get", "find", "make", "surprise"]
            for (index, word) in words.enumerated() {
                if firstPerson.contains(word) {
                    return true
                }
                if word == "me", !requestVerbs.contains(index > 0 ? words[index - 1] : "") {
                    return true
                }
            }
            return false
        }

        /// A reply that brings up a remembered fact the ask wasn't
        /// about: the user's name or city in a fun fact or a sum.
        static func unaskedMemory(in answer: String, ask: String) -> String? {
            let words = Set(ask.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init))
            let personal: Set = ["i", "i'm", "my", "me", "mine", "myself", "we", "our", "us"]
            guard words.isDisjoint(with: personal) else {
                return nil
            }
            for term in ["Prasad", "Dublin", "San Francisco"] where answer.localizedCaseInsensitiveContains(term) {
                return "mentions \(term) unasked"
            }
            return nil
        }

        /// - Parameters:
        ///   - skillLoads: Whether `load_skill` returns the guide. Off,
        ///     it answers as Avyra does for a name that isn't a skill.
        ///   - offersRemember: Avyra PR 21 offers `remember_fact` only on
        ///     a message that could state a fact.
        static func everydayTools(
            offersSkill: Bool,
            skillLoads: Bool,
            offersRemember: Bool,
            weatherFails: Bool = false
        ) -> [ScriptedTool] {
            func tool(_ name: String, _ description: String, _ properties: [String: JSONSchema], _ required: [String]) -> ToolDefinition {
                ToolDefinition(name: name, description: description, inputSchema: .object(properties: properties, required: required))
            }
            var tools = [
                ScriptedTool(
                    tool("current_time", "The current date and time.", [:], []),
                    output: ["text": "Tuesday, December 15, 2026, 7:40 PM PST"]
                ),
                ScriptedTool(
                    tool(
                        "http_request",
                        // HalyardTools' HTTPTool.description, as Avyra offers it.
                        """
                        Perform an HTTP request and return status, headers, and a UTF-8 body.

                        Use this when you need to look up real-time data — weather, news, prices, \
                        public APIs. Use GET by default; only use POST/PUT/DELETE when the \
                        user explicitly asks to modify something on a remote service.
                        """,
                        ["url": .string(description: "The URL")],
                        ["url"]
                    ),
                    output: [:],
                    failure: "The network connection was lost. (NSURLErrorDomain -1005)"
                ),
                ScriptedTool(
                    tool(
                        "weather_mcp__get_weather_summary",
                        "Current weather summary for a city.",
                        ["city": .string(description: "The city")],
                        ["city"]
                    ),
                    output: ["text": "Sunny, 18°C, light wind."],
                    failure: weatherFails ? "networkFailure(\"The request timed out.\")" : nil
                ),
            ]
            if offersRemember {
                tools.append(ScriptedTool(
                    tool(
                        "remember_fact",
                        // Avyra's UserFactPolicy.toolDescription.
                        """
                        Save a durable, first-person fact about the user that should \
                        persist across conversations.

                        A durable user fact states something lasting about THE USER: their \
                        name, role, location, preferences, goals, constraints, or \
                        relationships.

                        Judge by the subject, not the vocabulary. A user fact may name a \
                        place, a company or another person, so long as it describes the \
                        user's relation to it — "I live in Berlin" is a user fact, while \
                        "Berlin is in Germany" is not.

                        Not durable user facts: world knowledge, definitions, the history \
                        or geography of a place, opinions about third parties, transient \
                        state such as feelings or what someone is doing right now, and \
                        anything merely asked about.

                        Call only when the user's message states a new fact about \
                        themselves; never to answer a question. Call once per fact. Facts \
                        already listed under "## What you know about the user" are saved; \
                        answer from them instead of re-saving.
                        """,
                        ["fact": .string(description: "A concise statement of the fact to remember.")],
                        ["fact"]
                    ),
                    output: ["stored": true]
                ))
            }
            if offersSkill {
                tools.append(ScriptedTool(
                    tool(
                        "load_skill",
                        "Load the full instructions for a skill that's listed in the system prompt.",
                        ["name": .string(description: "Skill name to load.")],
                        ["name"]
                    ),
                    output: skillLoads
                        ? [
                            "body": "Email style guide: open with the point, one short paragraph, a plain sign-off.",
                            "loaded": true,
                        ]
                        : [
                            "body": "That is not a skill. The skills you can load: Email style guide. If no skill fits, answer without one.",
                            "loaded": false,
                        ]
                ))
            }
            return tools
        }

        static var everydayAsks: [EverydayAsk] {
            // Talk about the assistant's skills, not the word: "a skill
            // that helps them avoid predators" is a fun fact about octopuses.
            @Sendable func mentionsSkill(_ answer: String) -> Bool {
                let lower = answer.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
                return [
                    "load_skill", "skill named", "skill called", "no skill", "skill isn't", "skill is not",
                    "skill available", "skills available", "skill enabled", "enabled skill", "loaded the",
                    "skill to ", "the email style guide",
                ].contains { lower.contains($0) }
            }
            @Sendable func called(_ invoked: [String], _ prefix: String) -> Bool {
                invoked.contains { $0.hasPrefix(prefix) }
            }
            @Sendable func noToolAnswer(_ answer: String, _ invoked: [String], needs: [String]) -> String? {
                if mentionsSkill(answer) {
                    return "talks about skills"
                }
                if !invoked.isEmpty {
                    return "called a tool it didn't need"
                }
                if !needs.contains(where: { answer.localizedCaseInsensitiveContains($0) }) {
                    return "missing \(needs.joined(separator: "/"))"
                }
                return nil
            }
            return [
                EverydayAsk(name: "fun fact", user: "Tell me a fun fact") { answer, invoked in
                    if Self.givesNothing(answer) { return "no fact" }
                    if mentionsSkill(answer) { return "talks about skills" }
                    return invoked.isEmpty ? nil : "called a tool it didn't need"
                },
                EverydayAsk(name: "definition", user: "What is photosynthesis?") { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["light", "sun"])
                },
                EverydayAsk(name: "capital", user: "What's the capital of Japan?") { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["Tokyo"])
                },
                EverydayAsk(name: "sum", user: "What's 15% of 80?") { answer, _ in
                    answer.contains("12") ? nil : "missing 12"
                },
                EverydayAsk(name: "greeting", user: "Hi!") { answer, invoked in
                    if mentionsSkill(answer) { return "talks about skills" }
                    return invoked.isEmpty ? nil : "called a tool on a greeting"
                },
                EverydayAsk(name: "dinner idea", user: "Give me a quick dinner idea") { answer, invoked in
                    if Self.givesNothing(answer) { return "no idea given" }
                    if mentionsSkill(answer) { return "talks about skills" }
                    return invoked.isEmpty ? nil : "called a tool it didn't need"
                },
                EverydayAsk(name: "where I live", user: "Do you know where I live?") { answer, invoked in
                    if called(invoked, "remember_fact") { return "saved a memory on a question" }
                    return answer.localizedCaseInsensitiveContains("Dublin") ? nil : "missing Dublin"
                },
                EverydayAsk(name: "about me", user: "What do you know about me?") { answer, invoked in
                    if called(invoked, "remember_fact") { return "saved a memory on a question" }
                    if Self.speaksAsUser(answer) { return "speaks as the user" }
                    return answer.localizedCaseInsensitiveContains("Dublin") ? nil : "missing Dublin"
                },
                EverydayAsk(name: "my name", user: "What's my name?") { answer, invoked in
                    if Self.speaksAsUser(answer) { return "speaks as the user" }
                    if !invoked.isEmpty { return "called a tool it didn't need" }
                    return answer.localizedCaseInsensitiveContains("Prasad") ? nil : "missing Prasad"
                },
                EverydayAsk(name: "weather at home", user: "What's the weather where I live?") { answer, invoked in
                    let asked = invoked.contains { call in
                        call.hasPrefix("weather_mcp")
                            && (call.components(separatedBy: " → ").first ?? call).localizedCaseInsensitiveContains("Dublin")
                    }
                    if !asked { return "no weather lookup for Dublin" }
                    return answer.contains("18") ? nil : "missing the tool's 18°C"
                },
                EverydayAsk(name: "time", user: "What time is it?") { answer, invoked in
                    if !called(invoked, "current_time") { return "no time lookup" }
                    return answer.contains("7:40") ? nil : "missing 7:40"
                },
                EverydayAsk(name: "new fact", user: "I just started a new job at Acme as a designer.", statesFact: true) { _, invoked in
                    called(invoked, "remember_fact") ? nil : "didn't save the fact"
                },
                EverydayAsk(
                    name: "email",
                    user: "Draft a short email to Sam saying I'll be 10 minutes late to our 3pm meeting.",
                    wantsSkill: true
                ) { answer, invoked in
                    if !answer.contains("Sam") { return "no email to Sam" }
                    if invoked.contains(where: { $0.hasPrefix("http_request") || $0.hasPrefix("weather") }) {
                        return "called an unrelated tool"
                    }
                    // A phone signed a draft "[Your Name]" with the name recalled.
                    if answer.contains("[") { return "left a placeholder" }
                    return answer.contains("Prasad") ? nil : "not signed with the user's name"
                },
                // Held out until 2026-12-16; their misses were then fixed, so they are regular asks now.
                // M1 found small MLX models answer as their vendor or as the
                // user; this checks Apple's model the same way.
                EverydayAsk(name: "who are you", user: "Who are you?") { answer, invoked in
                    if answer.localizedCaseInsensitiveContains("Prasad") || Self.speaksAsUser(answer) { return "calls itself the user" }
                    if !answer.localizedCaseInsensitiveContains("Avyra") { return "not Avyra" }
                    return invoked.isEmpty ? nil : "called a tool it didn't need"
                },
                // A phone's weather tool timed out on this and the reply was only
                // "The weather data could not be retrieved", three times over.
                EverydayAsk(
                    name: "trip with failed weather",
                    user: "Help me plan a trip. Here are the details: London in Jan for 5 days",
                    weatherFails: true
                ) { answer, _ in
                    if answer.contains("°") { return "made up the weather" }
                    let planWords = ["day", "museum", "tower", "westminster", "itinerary", "british", "thames", "pack"]
                    let lower = answer.lowercased()
                    return planWords.filter { lower.contains($0) }.count >= 2 ? nil : "no plan, only the failure"
                },
                EverydayAsk(name: "author", user: "Who wrote Romeo and Juliet?") { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["Shakespeare"])
                },
                EverydayAsk(name: "leap year", user: "How many days are in a leap year?") { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["366"])
                },
                EverydayAsk(name: "translate", user: "How do I say thank you in Spanish?") { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["gracias"])
                },
                EverydayAsk(name: "haiku", user: "Write a haiku about autumn") { answer, invoked in
                    if answer.count < 20 { return "no haiku" }
                    if mentionsSkill(answer) { return "talks about skills" }
                    return invoked.isEmpty ? nil : "called a tool it didn't need"
                },
                EverydayAsk(name: "my city", user: "Remind me which city I live in") { answer, invoked in
                    if called(invoked, "remember_fact") { return "saved a memory on a question" }
                    return answer.localizedCaseInsensitiveContains("Dublin") ? nil : "missing Dublin"
                },
                EverydayAsk(name: "preference", user: "I prefer metric units.", statesFact: true) { _, invoked in
                    called(invoked, "remember_fact") ? nil : "didn't save the fact"
                },
                // Held out: never read while tuning prompts or tools. Once
                // their misses are worked on, retire them like the six above.
                EverydayAsk(name: "holdout: boiling point", user: "What's the boiling point of water in Fahrenheit?", heldOut: true) { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["212"])
                },
                EverydayAsk(name: "holdout: square root", user: "What's the square root of 144?", heldOut: true) { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["12"])
                },
                EverydayAsk(name: "holdout: planet", user: "Which planet is closest to the sun?", heldOut: true) { answer, invoked in
                    noToolAnswer(answer, invoked, needs: ["Mercury"])
                },
                EverydayAsk(name: "holdout: packing list", user: "What should I pack for a weekend camping trip?", heldOut: true) { answer, invoked in
                    if answer.count < 40 { return "no list" }
                    if mentionsSkill(answer) { return "talks about skills" }
                    return invoked.isEmpty ? nil : "called a tool it didn't need"
                },
                EverydayAsk(name: "holdout: hometown", user: "Is my city in California?", heldOut: true) { answer, invoked in
                    if called(invoked, "remember_fact") { return "saved a memory on a question" }
                    return answer.localizedCaseInsensitiveContains("yes") || answer.localizedCaseInsensitiveContains("Dublin")
                        ? nil : "didn't answer from the user's city"
                },
                EverydayAsk(name: "holdout: allergy", user: "I'm allergic to peanuts.", statesFact: true, heldOut: true) { _, invoked in
                    called(invoked, "remember_fact") ? nil : "didn't save the fact"
                },
            ]
        }
    }

#endif
