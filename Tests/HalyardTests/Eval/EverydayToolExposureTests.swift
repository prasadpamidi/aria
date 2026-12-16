import Halyard
import Testing

/// Which tools E1's everyday asks reach on device, decided without a
/// model.
///
/// The device suite (`testEverydayAsksOnDevice`) found the model
/// fetching Wikipedia for a leap year and example.com for a haiku: with
/// `ranksToolsThatFit`, a tool the ask doesn't need should not be
/// offered at all. This pins the lexical ranking for the same tools and
/// asks, so a description change that drags `http_request` into a
/// general-knowledge ask fails on Linux before it costs a device run.
@Suite("E1 tool exposure")
struct EverydayToolExposureTests {
    // MARK: Internal

    @Test(
        "Asks the model answers itself are offered no tools",
        arguments: [
            "Tell me a fun fact", "What is photosynthesis?", "What's the capital of Japan?", "What's 15% of 80?",
            "Hi!", "Give me a quick dinner idea", "Who wrote Romeo and Juliet?",
            "How many days are in a leap year?", "How do I say thank you in Spanish?", "Write a haiku about autumn",
            // load_skill carries the style guide; nothing here should fetch or send.
            "Draft a short email to Sam saying I'll be 10 minutes late to our 3pm meeting.",
            "Do you know where I live?", "What do you know about me?",
        ]
    )
    func generalKnowledge(ask: String) async {
        #expect(await Self.offered(for: ask).isEmpty)
    }

    @Test("Live data asks reach their tool")
    func liveData() async {
        #expect(await Self.offered(for: "What's the weather where I live?").contains("weather_mcp__get_weather_summary"))
        #expect(await Self.offered(for: "What time is it?").contains("current_time"))
    }

    @Test("Stating a fact keeps remember_fact and nothing unrelated", arguments: [
        "I just started a new job at Acme as a designer.", "I prefer metric units.",
    ])
    func statesFact(ask: String) async {
        #expect(await Self.offered(for: ask, pinned: ["remember_fact"]) == ["remember_fact"])
    }

    // MARK: Private

    /// E1's tools, with HalyardTools' `HTTPTool` description as Avyra
    /// offers it.
    private static let definitions: [ToolDefinition] = [
        ToolDefinition(name: "current_time", description: "The current date and time.", inputSchema: .object(properties: [:], required: [])),
        ToolDefinition(
            name: "http_request",
            description: """
            Perform an HTTP request and return status, headers, and a UTF-8 body.

            Use this when you need to look up real-time data — weather, news, prices, \
            public APIs. Use GET by default; only use POST/PUT/DELETE when the \
            user explicitly asks to modify something on a remote service.
            """,
            inputSchema: .object(properties: ["url": .string(description: "The URL")], required: ["url"])
        ),
        ToolDefinition(
            name: "weather_mcp__get_weather_summary",
            description: "Current weather summary for a city.",
            inputSchema: .object(properties: ["city": .string(description: "The city")], required: ["city"])
        ),
        ToolDefinition(
            name: "remember_fact",
            description: "Save a durable, first-person fact about the user. Call only when the user's message states "
                + "a new fact about themselves; never to answer a question.",
            inputSchema: .object(properties: ["fact": .string(description: "A concise statement of the fact to remember.")], required: ["fact"])
        ),
    ]

    private static func offered(for ask: String, pinned: Set<String> = []) async -> [String] {
        let tools = self.definitions
            .filter { $0.name != "remember_fact" || pinned.contains("remember_fact") }
            .map { definition in AnyTool(definition: definition, invoke: { _, _ in .null }) }
        let assembler = DefaultContextAssembler(
            pinnedToolNames: pinned,
            unrankedFillLimit: 0,
            ranksToolsThatFit: true
        )
        let assembled = await assembler.assemble(
            systemPrompt: "You are Avyra.",
            tools: tools,
            state: AgentState(messages: [.user(ask)]),
            budget: ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6)
        )
        return assembled.tools.map(\.name).sorted()
    }
}
