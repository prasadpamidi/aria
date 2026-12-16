import Foundation
import Testing
@testable import Halyard

// MARK: - ToolWorkingSetTests

@Suite("Tool working set (T1)")
struct ToolWorkingSetTests {
    @Test("Tools called in the last turns form the working set, most recent first, and older ones decay")
    func workingSetDecays() {
        let messages: [Message] = [
            .user("one"), .assistant("", toolCalls: [Self.call("a")]), .tool(callId: "a", text: "ok"), .assistant("done"),
            .user("two"), .assistant("", toolCalls: [Self.call("b")]), .tool(callId: "b", text: "ok"), .assistant("done"),
            .user("three"), .assistant("fine"),
            .user("four"), .assistant("", toolCalls: [Self.call("c")]), .tool(callId: "c", text: "ok"), .assistant("done"),
            .user("now"),
        ]
        #expect(DefaultContextAssembler.workingSet(in: messages, turns: 3) == ["c", "b"])
        #expect(DefaultContextAssembler.workingSet(in: messages, turns: 4) == ["c", "b", "a"])
        #expect(DefaultContextAssembler.workingSet(in: messages, turns: 0).isEmpty)
    }

    @Test("A family is the tools sharing the most name segments, and needs at least two")
    func families() {
        let names = [
            "simplemcp__get_weather", "simplemcp__get_forecast", "current_time",
            "hub__gmail_search_messages", "hub__gmail_archive_message", "hub__outlook_search_messages",
            "get_status", "get_profile",
        ]
        #expect(DefaultContextAssembler.family(of: ["simplemcp__get_weather"], among: names) == ["simplemcp__get_forecast"])
        #expect(DefaultContextAssembler.family(of: ["hub__gmail_search_messages"], among: names) == ["hub__gmail_archive_message"])
        #expect(DefaultContextAssembler.family(of: ["get_status"], among: names).isEmpty)
    }

    @Test("A follow-up that names no tool is offered the tool its task used, and its sibling")
    func followUpKeepsItsTool() async {
        let tools = [
            Self.tool("simplemcp__get_weather", "Get the current weather for a city."),
            Self.tool("simplemcp__get_forecast", "Get the multi-day weather forecast for a city."),
            Self.tool("niora__log_weight", "Log a body weight measurement."),
            Self.tool("niora__log_water", "Log water the user drank."),
            Self.tool("current_time", "Get the current date and time."),
        ]
        let messages: [Message] = [
            .user("What's the weather in Tokyo?"),
            .assistant("", toolCalls: [Self.call("simplemcp__get_weather")]),
            .tool(callId: "simplemcp__get_weather", text: "12°C"),
            .assistant("Tokyo is 12°C."),
            .user("And tomorrow?"),
        ]
        let budget = ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 2)
        let assembled = await DefaultContextAssembler(unrankedFillLimit: 0).assemble(
            systemPrompt: nil,
            tools: tools,
            state: AgentState(messages: messages),
            budget: budget
        )
        #expect(Set(assembled.tools.map(\.name)) == ["simplemcp__get_weather", "simplemcp__get_forecast"])

        let off = await DefaultContextAssembler(unrankedFillLimit: 0, workingSetTurns: 0).assemble(
            systemPrompt: nil,
            tools: tools,
            state: AgentState(messages: messages),
            budget: budget
        )
        #expect(off.tools.isEmpty, "with the working set off, a follow-up gets nothing: \(off.tools.map(\.name))")
    }

    @Test("A message about something else still gets its own best match first")
    func newTaskLeads() async {
        let tools = [
            Self.tool("simplemcp__get_weather", "Get the current weather for a city."),
            Self.tool("simplemcp__get_forecast", "Get the multi-day weather forecast for a city."),
            Self.tool("niora__log_weight", "Log a body weight measurement."),
            Self.tool("niora__log_water", "Log water the user drank."),
        ]
        let messages: [Message] = [
            .user("What's the weather in Tokyo?"),
            .assistant("", toolCalls: [Self.call("simplemcp__get_weather")]),
            .tool(callId: "simplemcp__get_weather", text: "12°C"),
            .assistant("Tokyo is 12°C."),
            .user("Log my weight, 82 kg"),
        ]
        let assembled = await DefaultContextAssembler(unrankedFillLimit: 0).assemble(
            systemPrompt: nil,
            tools: tools,
            state: AgentState(messages: messages),
            budget: ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 2)
        )
        #expect(assembled.tools.first?.name == "niora__log_weight")
        #expect(assembled.tools.map(\.name).contains("simplemcp__get_weather"))
    }

    static func call(_ name: String) -> ToolCall {
        ToolCall(id: name, name: name, arguments: .object([:]))
    }

    static func tool(_ name: String, _ description: String) -> AnyTool {
        AnyTool(definition: ToolDefinition(name: name, description: description, inputSchema: .object(properties: [:]))) { _, _ in
            .null
        }
    }
}
