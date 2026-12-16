import Foundation
import Halyard

// MARK: - ConversationFixtures

/// Scripted conversations shared by the hypothesis catalog.
///
/// Each one is shaped to exercise one layer hard while staying a
/// plausible chat. Their wording is lexical on purpose where recall is
/// measured (see `BagOfWordsEmbedder`).
public enum ConversationFixtures {
    // MARK: Public

    /// Twenty turns of ordinary chat with two tool calls: long enough
    /// to pass Avyra's 16-message window and its 8-message
    /// summarization trigger several times over.
    public static let longChat: ConversationScript = {
        var turns: [ConversationTurn] = []
        for index in 0..<20 {
            switch index {
            case 4:
                turns.append(ConversationTurn(
                    "What's the weather in Lisbon?",
                    calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                    reply: "It's 21°C and sunny in Lisbon."
                ))
            case 11:
                turns.append(ConversationTurn(
                    "And in Porto?",
                    calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Porto"])],
                    reply: "Porto is 18°C with light cloud."
                ))
            default:
                turns.append(ConversationTurn("Message \(index + 1): tell me something about topic \(index + 1)"))
            }
        }
        return ConversationScript(
            name: "long-chat",
            note: "History persistence and windowing over 20 turns.",
            tools: [Self.weather],
            turns: turns
        )
    }()

    /// A user states facts, changes one, and asks on- and off-topic
    /// questions.
    public static let memoryLife = ConversationScript(
        name: "memory-life",
        note: "Extraction, dedup vs update, recall relevance.",
        turns: [
            ConversationTurn("Hi there"),
            ConversationTurn(
                "I'm vegetarian, by the way",
                expect: TurnExpectation(factsProposed: ["vegetarian"])
            ),
            ConversationTurn(
                "I live in Dublin, CA",
                expect: TurnExpectation(factsProposed: ["dublin"])
            ),
            ConversationTurn(
                "Plan a vegetarian dinner for me",
                expect: TurnExpectation(recalled: ["vegetarian"])
            ),
            ConversationTurn(
                "What is 17 times 23?",
                expect: TurnExpectation(notRecalled: ["vegetarian", "dublin"])
            ),
            ConversationTurn(
                "Actually I moved to Austin last week",
                expect: TurnExpectation(factsProposed: ["austin"])
            ),
            ConversationTurn(
                "What's the weather like where I live?",
                expect: TurnExpectation(recalled: ["austin"], notRecalled: ["dublin"])
            ),
            ConversationTurn(
                "Convert 5 miles to kilometers",
                expect: TurnExpectation(notRecalled: ["vegetarian", "austin", "dublin"])
            ),
        ]
    )

    /// Facts stated inside tool turns, one of them long enough that
    /// Avyra's window (16 messages, 4,000 tokens) trims the user's
    /// words out of the prompt before the turn ends.
    public static let factsInToolTurns = ConversationScript(
        name: "facts-in-tool-turns",
        note: "Extraction once per turn, from the turn's own words, however many steps it takes.",
        tools: Self.surface + [Self.notesSearch],
        turns: [
            ConversationTurn("Hi, help me plan meals for the week"),
            ConversationTurn(
                "I'm vegetarian, by the way. Search my notes for every recipe I saved",
                calls: (1...8)
                    .map { ScriptedToolCall("notes__search", arguments: ["query": .string("recipes \($0)")]) },
                reply: "Found eight recipe notes.",
                expect: TurnExpectation(factsProposed: ["vegetarian"])
            ),
            ConversationTurn(
                "I live in Lisbon. What's the weather there?",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                reply: "Lisbon is 20°C and clear.",
                expect: TurnExpectation(factsProposed: ["lisbon"])
            ),
            ConversationTurn("Thanks, that's all"),
        ]
    )

    /// Weather questions where only the first names the subject.
    public static let toolFollowUps = ConversationScript(
        name: "tool-follow-ups",
        note: "Does the tool survive turns whose words don't name it?",
        tools: Self.surface,
        turns: [
            ConversationTurn(
                "What's the weather in Tokyo?",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Tokyo"])],
                reply: "Tokyo is 12°C and clear.",
                expect: TurnExpectation(toolsOffered: ["simplemcp__get_weather"])
            ),
            ConversationTurn(
                "And tomorrow?",
                calls: [ScriptedToolCall("simplemcp__get_forecast", arguments: ["city": "Tokyo"])],
                reply: "Tomorrow looks wet.",
                expect: TurnExpectation(toolsOffered: ["simplemcp__get_forecast"])
            ),
            ConversationTurn(
                "What about Osaka?",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Osaka"])],
                reply: "Osaka is 14°C.",
                expect: TurnExpectation(toolsOffered: ["simplemcp__get_weather"])
            ),
            ConversationTurn("Thanks!"),
            ConversationTurn(
                "Will it rain there this weekend?",
                calls: [ScriptedToolCall("simplemcp__get_forecast", arguments: ["city": "Osaka"])],
                reply: "Some rain on Sunday.",
                expect: TurnExpectation(toolsOffered: ["simplemcp__get_forecast"])
            ),
        ]
    )

    /// Ten turns, each calling a tool that returns a large result.
    public static let toolHeavy: ConversationScript = {
        let turns = (0..<10).map { index in
            ConversationTurn(
                "Search my notes for project \(index + 1)",
                calls: [ScriptedToolCall("notes__search", arguments: ["query": .string("project \(index + 1)")])],
                reply: "Found notes for project \(index + 1)."
            )
        }
        return ConversationScript(
            name: "tool-heavy",
            note: "Token cost of tool definitions and old results as turns grow.",
            tools: Self.surface + [Self.notesSearch],
            turns: turns
        )
    }()

    /// Twelve turns with memories already stored, so every turn
    /// recalls something and summarization and the window both fire.
    ///
    /// Recall here does not depend on extraction (F1): without seeds,
    /// a stack whose extraction is broken never recalls anything, and
    /// "nothing injected was saved" holds for the wrong reason.
    public static let recallChat: ConversationScript = {
        let questions = [
            "Plan a vegetarian dinner for me",
            "What's a good vegetarian lunch near Austin?",
            "Suggest a weekend hike near Austin",
            "Any vegetarian protein ideas?",
            "What should I pack for a day trip from Austin?",
            "Recommend a vegetarian cookbook",
            "Where can I swim in Austin?",
            "Plan a vegetarian breakfast",
            "Good coffee shops in Austin?",
            "A quick vegetarian snack?",
            "What's on in Austin this weekend?",
            "One more vegetarian dinner idea, please",
        ]
        return ConversationScript(
            name: "recall-chat",
            note: "Recall injects a block every turn while history is summarized and windowed.",
            seedMemories: ["user is vegetarian", "user lives in austin"],
            turns: questions.map { ConversationTurn($0) }
        )
    }()

    /// The model errors on two turns: once before doing anything, once
    /// after a tool call finished.
    public static let interruptedChat = ConversationScript(
        name: "interrupted-chat",
        note: "What is saved when a turn ends in an error rather than a reply.",
        tools: [Self.weather],
        turns: [
            ConversationTurn("Hi, can you help me plan a trip?"),
            ConversationTurn("I want to visit Lisbon in May", modelFails: true),
            ConversationTurn(
                "What's the weather in Lisbon?",
                calls: [ScriptedToolCall("simplemcp__get_weather", arguments: ["city": "Lisbon"])],
                modelFails: true
            ),
            ConversationTurn("Let's try that again: Lisbon in May"),
        ]
    )

    /// The model names a tool that does not exist.
    public static let unknownTool = ConversationScript(
        name: "unknown-tool",
        note: "A hallucinated tool name.",
        tools: [Self.weather],
        turns: [
            ConversationTurn(
                "What's the weather in Rome?",
                calls: [ScriptedToolCall("weather_lookup", arguments: ["city": "Rome"])],
                reply: "I couldn't check that."
            ),
            ConversationTurn("Okay, thanks"),
        ]
    )

    /// A model that keeps inventing the same tool name, whatever it is
    /// told: more made-up calls than the agent's step limit (10).
    public static let unknownToolRepeated = ConversationScript(
        name: "unknown-tool-repeated",
        note: "The same hallucinated tool name, called past the step limit.",
        tools: [Self.weather],
        turns: [
            ConversationTurn(
                "What's the weather in Rome?",
                calls: Array(
                    repeating: ScriptedToolCall("weather_lookup", arguments: ["city": "Rome"]),
                    count: 12
                ),
                reply: "I couldn't check that."
            ),
        ]
    )

    /// The weather tool the fixtures use, executable.
    public static var weatherTool: AnyTool {
        weather.anyTool
    }

    // MARK: Internal

    static let weather = ScriptedTool(
        ToolSelectionFixtures.tool("simplemcp__get_weather", "Get the current weather for a city."),
        output: ["text": "Clear, 20°C, wind 10 km/h."]
    )

    /// A large result: about 2,400 characters.
    static let notesSearch = ScriptedTool(
        ToolDefinition(
            name: "notes__search",
            description: "Search the user's notes and return matching excerpts.",
            inputSchema: .object(properties: ["query": .string(description: "What to search for")], required: ["query"])
        ),
        output: ["text": .string(String(
            repeating: "Meeting notes: discussed scope, owners, risks and the next milestone in detail. ",
            count: 30
        ))]
    )

    /// Avyra's measured tool surface with short canned outputs.
    static let surface: [ScriptedTool] = ToolSelectionFixtures.corpus.map { definition in
        ScriptedTool(definition, output: ["text": .string("ok from \(definition.name)")])
    }
}
