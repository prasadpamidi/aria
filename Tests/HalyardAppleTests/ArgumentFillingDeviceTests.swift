#if canImport(FoundationModels)

    import Halyard
    import HalyardApple
    import FoundationModels
    import XCTest

    // MARK: - ArgumentFillingDeviceTests

    /// G1g on the real model: does the on-device model fill a tool's
    /// arguments? G1e's device run found every weather call arriving as
    /// `argumentsJSON: "{}"`, even for "What's the weather in Dublin
    /// today?", on the one-string bridge Avyra's MCP tools use. This
    /// asks the same questions of four argument shapes in a bare
    /// session: the free string with the test bridge's guide, the free
    /// string with Avyra's guide and an example, a typed schema built
    /// at run time (`DynamicGenerationSchema` from the MCP schema), and
    /// a compile-time `@Generable` struct.
    ///
    /// Mac only, through `bundle exec fastlane harness_stress
    /// deterministic:false test:testArgumentFillingOnDevice suite:ArgumentFillingDeviceTests`.
    @available(iOS 26.0, macOS 26.0, *)
    final class ArgumentFillingDeviceTests: XCTestCase {
        // MARK: Internal

        override func setUpWithError() throws {
            try XCTSkipUnless(
                ProcessInfo.processInfo.environment["HALYARD_RUN_STRESS_DEVICE"] == "1",
                "Runs a real model; set HALYARD_RUN_STRESS_DEVICE=1"
            )
            try XCTSkipUnless(SystemLanguageModel.default.isAvailable, "Requires an available on-device model")
        }

        func testArgumentFillingOnDevice() async throws {
            let repeats = ProcessInfo.processInfo.environment["HALYARD_ARGS_REPEATS"].flatMap(Int.init) ?? 3
            var lines = [
                "## Argument filling on device (G1g)",
                "",
                "\(repeats) runs of each question per shape, a bare session with one weather tool.",
                "",
                "| Shape | Calls | Right city | Empty arguments | Other | No call | Mean ms |",
                "| --- | --- | --- | --- | --- | --- | --- |",
            ]
            var samples: [String] = []
            for shape in Shape.allCases {
                var tally = Tally()
                for _ in 0..<repeats {
                    for question in Self.questions {
                        let calls = Recorder()
                        let session = LanguageModelSession(
                            tools: [shape.tool(calls)],
                            instructions: "You are a helpful assistant. Use the tools when they help."
                        )
                        let clock = ContinuousClock()
                        let started = clock.now
                        var answer = ""
                        do {
                            answer = try await session.respond(to: question.text).content
                        } catch {
                            answer = "error: \(error)"
                        }
                        tally.milliseconds += Self.milliseconds(clock.now - started)
                        tally.turns += 1
                        let seen = calls.arguments
                        tally.add(seen, city: question.city)
                        if samples.count < 4 * Shape.allCases.count,
                           samples.filter({ $0.hasPrefix("- \(shape.rawValue)") }).count < 3 {
                            samples.append("- \(shape.rawValue) · \(question.city): \(seen) → \(answer.prefix(80))")
                        }
                    }
                }
                let mean = tally.turns == 0 ? 0 : tally.milliseconds / tally.turns
                lines.append(
                    "| \(shape.rawValue) | \(tally.calls) | \(tally.right) | \(tally.empty) | \(tally.other) "
                        + "| \(tally.noCall) of \(tally.turns) | \(mean) |"
                )
            }
            lines += ["", "Tool card description: \(Weather.cardDescription.debugDescription)"]
            lines += ["", "Samples (arguments the tool received → answer):", ""] + samples
            let markdown = lines.joined(separator: "\n")
            print("\n" + markdown + "\n")
            if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_DEVICE_REPORT"] {
                let existing = (try? String(contentsOfFile: path, encoding: .utf8)).map { $0 + "\n\n" } ?? ""
                try (existing + markdown).write(toFile: path, atomically: true, encoding: .utf8)
            }
        }

        // MARK: Private

        private struct Question {
            let text: String
            let city: String
        }

        private struct Tally {
            var calls = 0
            var right = 0
            var empty = 0
            var other = 0
            var noCall = 0
            var turns = 0
            var milliseconds = 0

            mutating func add(_ seen: [String], city: String) {
                if seen.isEmpty {
                    self.noCall += 1
                }
                for arguments in seen {
                    self.calls += 1
                    if arguments.lowercased().contains(city.lowercased()) {
                        self.right += 1
                    } else if ArgumentFillingDeviceTests.isEmpty(arguments) {
                        self.empty += 1
                    } else {
                        self.other += 1
                    }
                }
            }
        }

        private static let questions = [
            Question(text: "What's the weather in Dublin today?", city: "Dublin"),
            Question(text: "Is it raining in Lisbon right now?", city: "Lisbon"),
            Question(text: "How warm is it in Tokyo?", city: "Tokyo"),
        ]

        fileprivate static func isEmpty(_ arguments: String) -> Bool {
            let compact = arguments.filter { !$0.isWhitespace }
            return compact == "{}" || compact == "{\"argumentsJSON\":\"{}\"}" || compact.contains("\"city\":\"\"")
        }

        private static func milliseconds(_ duration: Duration) -> Int {
            let parts = duration.components
            return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
        }
    }

    // MARK: - Shapes

    @available(iOS 26.0, macOS 26.0, *)
    private enum Shape: String, CaseIterable {
        case freeString = "free string, test guide"
        case freeStringExample = "free string, Avyra guide + example"
        case avyraGuidePlain = "Avyra guide, plain description"
        case avyraGuideCard = "Avyra guide, tool card description"
        case testGuideCard = "test guide, tool card description"
        case testGuideSchema = "test guide, Avyra description"
        case exampleGuidePlain = "example guide, plain description"
        case avyraGuideSchema = "Avyra guide, Avyra description (Avyra today)"
        case schemaBridge = "halyard SchemaBridgeTool"
        case dynamicSchema = "typed at run time (DynamicGenerationSchema)"
        case generable = "typed at compile time (@Generable)"

        // MARK: Internal

        func tool(_ calls: Recorder) -> any FoundationModels.Tool {
            switch self {
            case .freeString:
                FreeStringWeather(calls: calls, description: Weather.description)
            case .freeStringExample:
                FreeStringExampleWeather(calls: calls, description: Weather.avyraDescription)
            case .avyraGuidePlain:
                AvyraGuideWeather(calls: calls, description: Weather.description)
            case .avyraGuideCard:
                AvyraGuideWeather(calls: calls, description: Weather.cardDescription)
            case .testGuideCard:
                FreeStringWeather(calls: calls, description: Weather.cardDescription)
            case .testGuideSchema:
                FreeStringWeather(calls: calls, description: Weather.avyraDescription)
            case .exampleGuidePlain:
                FreeStringExampleWeather(calls: calls, description: Weather.description)
            case .avyraGuideSchema:
                AvyraGuideWeather(calls: calls, description: Weather.avyraDescription)
            case .schemaBridge:
                SchemaBridgeTool(
                    AnyTool(definition: Weather.definition) { arguments, _ in
                        let data = (try? arguments.canonicalData()) ?? Data()
                        calls.record(String(data: data, encoding: .utf8) ?? "?")
                        return .object(["text": "Clear, 20°C, wind 10 km/h."])
                    }
                )
            case .dynamicSchema:
                DynamicWeather(calls: calls)
            case .generable:
                GenerableWeather(calls: calls)
            }
        }
    }

    private enum Weather {
        static let name = "simplemcp__get_weather"
        static let description = "Get the current weather for a city."
        static let avyraDescription = """
        [simplemcp] Get the current weather for a city.
        Input schema: {"type":"object","properties":{"city":{"type":"string","description":"The city"}},"required":["city"]}
        Send argumentsJSON as a JSON object with "city" (required). Example: {"city": "Tokyo"}
        """
        static let result = "{\"text\":\"Clear, 20°C, wind 10 km/h.\"}"
        static let definition = ToolDefinition(
            name: name,
            description: description,
            inputSchema: .object(properties: ["city": .string(description: "The city")], required: ["city"])
        )
        /// What the assembler sends when tools don't fit their share.
        static let cardDescription = ToolCard.compact(
            ToolDefinition(name: name, description: avyraDescription, inputSchema: definition.inputSchema)
        ).description
    }

    // MARK: - Recorder

    private final class Recorder: @unchecked Sendable {
        // MARK: Internal

        var arguments: [String] {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.seen
        }

        func record(_ arguments: String) {
            self.lock.lock()
            defer { self.lock.unlock() }
            self.seen.append(arguments)
        }

        // MARK: Private

        private let lock = NSLock()
        private var seen: [String] = []
    }

    // MARK: - Tools

    @available(iOS 26.0, macOS 26.0, *)
    private struct FreeStringWeather: FoundationModels.Tool {
        @Generable
        struct Arguments {
            @Guide(description: "Arguments as a JSON object, or {} when none are needed.")
            var argumentsJSON: String
        }

        let calls: Recorder
        let description: String

        var name: String { Weather.name }

        func call(arguments: Arguments) async throws -> String {
            self.calls.record(arguments.argumentsJSON)
            return Weather.result
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private struct FreeStringExampleWeather: FoundationModels.Tool {
        @Generable
        struct Arguments {
            @Guide(
                description: "The tool's arguments as a JSON object string. Send {} when the tool takes no "
                    + "arguments. Example: {\"city\": \"Tokyo\"}"
            )
            var argumentsJSON: String
        }

        let calls: Recorder
        let description: String

        var name: String { Weather.name }

        func call(arguments: Arguments) async throws -> String {
            self.calls.record(arguments.argumentsJSON)
            return Weather.result
        }
    }

    /// The guide Avyra's bridge and `StressPassthroughTool` use.
    @available(iOS 26.0, macOS 26.0, *)
    private struct AvyraGuideWeather: FoundationModels.Tool {
        @Generable
        struct Arguments {
            @Guide(
                description: "Arguments encoded as a JSON object matching the input schema in this tool's description. Send {} when the tool takes no arguments. Example: {\"city\": \"Tokyo\"}."
            )
            var argumentsJSON: String
        }

        let calls: Recorder
        let description: String

        var name: String { Weather.name }

        func call(arguments: Arguments) async throws -> String {
            self.calls.record(arguments.argumentsJSON)
            return Weather.result
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private struct DynamicWeather: FoundationModels.Tool {
        typealias Arguments = GeneratedContent

        let calls: Recorder

        var name: String { Weather.name }
        var description: String { Weather.description }

        var parameters: GenerationSchema {
            let root = DynamicGenerationSchema(
                name: "get_weather_arguments",
                properties: [
                    DynamicGenerationSchema.Property(
                        name: "city",
                        description: "The city",
                        schema: DynamicGenerationSchema(type: String.self)
                    ),
                ]
            )
            // A schema this small always builds; a failure here is a
            // FoundationModels change the report should show loudly.
            // swiftlint:disable:next force_try
            return try! GenerationSchema(root: root, dependencies: [])
        }

        func call(arguments: GeneratedContent) async throws -> String {
            self.calls.record(arguments.jsonString)
            return Weather.result
        }
    }

    @available(iOS 26.0, macOS 26.0, *)
    private struct GenerableWeather: FoundationModels.Tool {
        @Generable
        struct Arguments {
            @Guide(description: "The city")
            var city: String
        }

        let calls: Recorder

        var name: String { Weather.name }
        var description: String { Weather.description }

        func call(arguments: Arguments) async throws -> String {
            self.calls.record("{\"city\":\"\(arguments.city)\"}")
            return Weather.result
        }
    }

#endif
