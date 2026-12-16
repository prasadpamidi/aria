import Foundation
import Testing
@testable import Halyard

// MARK: - ToolCardTests

@Suite("Tool cards")
struct ToolCardTests {
    @Test("A card keeps the name, one sentence and an argument line, and drops schema prose")
    func cardShape() {
        let card = ToolCard.compact(Self.verbose)
        #expect(card.name == Self.verbose.name)
        #expect(card.description == """
        Search issues in GitHub by keyword, state or assignee.
        Arguments: query (string, required); limit (integer); state (open|closed|all).
        """)
        #expect(card.outputSchema == nil)
        #expect(card.promptGuidance == "Prefer this for bug reports.")
        guard case let .object(properties, required, _, _) = card.inputSchema else {
            Issue.record("card schema should stay an object")
            return
        }
        #expect(required == ["query"])
        #expect(properties["state"] == .string(enumValues: ["open", "closed", "all"]))
        #expect(properties["query"] == .string())
    }

    @Test("Bracketed headers and pasted schemas are skipped for the summary")
    func bridgeShape() {
        let text = """
        [MCP · hub] hub__github_search_issues

        Search issues in GitHub. Results include ids.

        Input schema:
        {"type":"object"}

        Send argumentsJSON as a JSON object, e.g. {"query": …}.
        """
        #expect(ToolCard.summary(of: text) == "Search issues in GitHub.")
    }

    @Test("Long sentences are cut on a word boundary")
    func longSummary() {
        let text = String(repeating: "word ", count: 60) + "end."
        let summary = ToolCard.summary(of: text)
        #expect(summary.count <= ToolCard.summaryLimit + 1)
        #expect(summary.hasSuffix("word…"))
    }

    @Test("Compacting a card changes nothing")
    func idempotent() {
        let card = ToolCard.compact(Self.verbose)
        #expect(ToolCard.compact(card) == card)
    }

    @Test("A tool without arguments gets no argument line")
    func noArguments() {
        let definition = ToolDefinition(
            name: "get_status",
            description: "Get the current status. It has no arguments.",
            inputSchema: .object(properties: [:])
        )
        #expect(ToolCard.compact(definition).description == "Get the current status.")
    }

    static let verbose = ToolDefinition(
        name: "hub__github_search_issues",
        description: """
        Search issues in GitHub by keyword, state or assignee. Results include each issue's id, title, \
        state, author, timestamps and a link.

        The connection must be authorized for the workspace.
        """,
        inputSchema: .object(
            properties: [
                "query": .string(description: "Free-text query, or the issue's id or URL."),
                "limit": .integer(description: "Maximum number of results to return, from 1 to 100."),
                "state": .string(description: "Only return items in this state.", enumValues: ["open", "closed", "all"]),
            ],
            required: ["query"]
        ),
        outputSchema: .object(properties: ["items": .array(items: .string())]),
        promptGuidance: "Prefer this for bug reports."
    )
}

// MARK: - ToolShareFitTests

@Suite("Tool share fit (S15)")
struct ToolShareFitTests {
    @Test("Selected tools over the share become cards, lowest-ranked first, and all stay offered")
    func cardsBeforeDropping() async {
        let recorder = AllocationRecorder()
        let assembler = DefaultContextAssembler(onAllocation: { recorder.store($0) })
        let budget = ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6)
        let tools = (0..<6).map { Self.verboseTool(index: $0) }
        let fullCost = tools.reduce(0) { $0 + HeuristicTokenCounter().count(tool: $1.definition) }
        #expect(fullCost > budget.toolTokenLimit, "fixture must start over the share")

        let assembled = await assembler.assemble(
            systemPrompt: "System.",
            tools: tools + [Self.plain("unrelated_weather", "Weather forecast.")],
            state: AgentState(messages: [.user("search the widget issues")]),
            budget: budget
        )
        #expect(assembled.allocation.toolTokens <= budget.toolTokenLimit)
        #expect(assembled.tools.count == 6, "\(assembled.tools.map(\.name))")
        let compacted = assembled.allocation.compactedToolNames ?? []
        #expect(!compacted.isEmpty)
        // The best match keeps its full text when the rest are enough.
        if compacted.count < assembled.tools.count, let first = assembled.tools.first {
            #expect(!compacted.contains(first.name))
        }
        #expect(recorder.last?.compactedToolNames == assembled.allocation.compactedToolNames)
    }

    @Test("A carded tool still runs")
    func cardsStayCallable() async throws {
        let assembler = DefaultContextAssembler()
        let tools = (0..<6).map { Self.verboseTool(index: $0) }
        let assembled = await assembler.assemble(
            systemPrompt: nil,
            tools: tools,
            state: AgentState(messages: [.user("search the widget issues")]),
            budget: ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6)
        )
        let card = try #require(assembled.tools.last)
        let output = try await card.invoke(.object([:]), ToolContext())
        #expect(output == .string("ran \(card.name)"))
    }

    @Test("When cards are not enough, the lowest-ranked tools go, never a required one")
    func dropsAfterCards() async {
        let budget = ContextBudget(total: 1200, reservedForOutput: 200, maxTools: 6)
        let tools = (0..<6).map { Self.verboseTool(index: $0) }
        let pinned = tools[5].name
        let assembler = DefaultContextAssembler(pinnedToolNames: [pinned])
        let assembled = await assembler.assemble(
            systemPrompt: nil,
            tools: tools,
            state: AgentState(messages: [.user("search the widget issues")]),
            budget: budget
        )
        #expect(assembled.allocation.toolTokens <= budget.toolTokenLimit)
        #expect(assembled.tools.count < 6)
        #expect(assembled.tools.contains { $0.name == pinned })
    }

    @Test("Tools that already fit are sent whole")
    func fittingToolsUntouched() async {
        let tools = [Self.plain("log_meal", "Log a meal."), Self.plain("get_weather", "Weather.")]
        let assembled = await DefaultContextAssembler().assemble(
            systemPrompt: nil,
            tools: tools,
            state: AgentState(messages: [.user("log my meal")]),
            budget: ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6)
        )
        #expect(assembled.allocation.compactedToolNames == nil)
        #expect(assembled.tools.map(\.definition) == tools.map(\.definition))
    }

    static func verboseTool(index: Int) -> AnyTool {
        let schema = JSONSchema.object(
            properties: [
                "query": .string(description: String(repeating: "Free-text query for widget issues. ", count: 4)),
                "limit": .integer(description: String(repeating: "Maximum number of results. ", count: 4)),
                "state": .string(description: "Only items in this state.", enumValues: ["open", "closed", "all"]),
            ],
            required: ["query"]
        )
        let description = "Search widget issues in service \(index) by keyword. "
            + String(repeating: "Results include ids, titles, authors, timestamps and links. ", count: 6)
        return AnyTool(definition: ToolDefinition(
            name: "service\(index)_search_widget_issues",
            description: description,
            inputSchema: schema
        )) { _, _ in .string("ran service\(index)_search_widget_issues") }
    }

    static func plain(_ name: String, _ description: String) -> AnyTool {
        AnyTool(definition: ToolDefinition(name: name, description: description, inputSchema: .object(properties: [:]))) { _, _ in
            .null
        }
    }
}

// MARK: - AllocationRecorder

private final class AllocationRecorder: @unchecked Sendable {
    var last: ContextAllocation? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.value
    }

    func store(_ allocation: ContextAllocation) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.value = allocation
    }

    private let lock = NSLock()
    private var value: ContextAllocation?
}
