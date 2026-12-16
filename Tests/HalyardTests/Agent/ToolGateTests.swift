@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - ToolGateTests

/// G3: a gate decides every call before it runs, from rules, grants and
/// the user, without a model call.
@Suite("The tool gate decides before a call runs")
struct ToolGateTests {
    // MARK: Internal

    @Test("Modes: read-only always runs; the rest follows the mode")
    func modesDecideByEffect() async {
        let call = Self.call("mail__send_email")
        let auto = ToolGate(mode: .auto)
        #expect(await auto.decide(call, effect: .readOnly, threadId: "t").allowed)
        let unanswered = await auto.decide(call, effect: .destructive, threadId: "t")
        #expect(!unanswered.allowed)
        #expect(unanswered.decider == .unanswered)

        #expect(await ToolGate(mode: .always).decide(call, effect: .destructive, threadId: "t").allowed)
        #expect(await !ToolGate(mode: .never).decide(call, effect: .sideEffecting, threadId: "t").allowed)
        #expect(await ToolGate(mode: .never).decide(call, effect: .readOnly, threadId: "t").allowed)
        let only = ToolGate(mode: .only(["mail__send_email"]))
        #expect(await only.decide(call, effect: .destructive, threadId: "t").allowed)
        #expect(await !only.decide(Self.call("files__delete"), effect: .destructive, threadId: "t").allowed)
    }

    @Test("An unknown effect is treated as destructive")
    func unknownEffectAsks() async {
        let asks = Names()
        let gate = ToolGate(mode: .auto) { request in
            asks.append(request.call.name)
            return .allowOnce
        }
        let decision = await gate.decide(Self.call("notes__save"), effect: nil, threadId: "t")
        #expect(decision.allowed)
        #expect(decision.decider == .user)
        #expect(asks.values == ["notes__save"])
    }

    @Test("Allowed once asks again; allowed for the thread does not, on that thread only")
    func grantsLastForTheThread() async {
        let asks = Names()
        let grants = InMemoryToolGrantStore()
        let gate = ToolGate(mode: .auto, grants: grants) { request in
            asks.append(request.call.name)
            return request.call.name == "calendar" ? .allowForThread : .allowOnce
        }
        for _ in 0..<2 {
            _ = await gate.decide(Self.call("calendar"), effect: .sideEffecting, threadId: "t")
            _ = await gate.decide(Self.call("mail"), effect: .destructive, threadId: "t")
        }
        // A new gate over the same store, as the next send builds.
        let rebuilt = ToolGate(mode: .auto, grants: grants) { request in
            asks.append(request.call.name)
            return .allowOnce
        }
        let granted = await rebuilt.decide(Self.call("calendar"), effect: .sideEffecting, threadId: "t")
        _ = await rebuilt.decide(Self.call("calendar"), effect: .sideEffecting, threadId: "other")

        #expect(granted.decider == .grant)
        #expect(asks.values == ["calendar", "mail", "mail", "calendar"])
    }

    @Test("A denied call does not run and the model reads why")
    func deniedCallDoesNotRun() async {
        let gate = ToolGate(mode: .auto) { _ in .deny(reason: "the user said no") }
        let ran = Names()
        let pipeline = ToolInvocationPipeline(scope: ToolCallScope(threadId: "t", runId: "r", gate: gate))
        let invocation = await pipeline.invoke(Self.call("files__delete"), effect: .destructive) {
            ran.append("files__delete")
            return .text("deleted")
        }

        #expect(ran.values.isEmpty)
        #expect(!invocation.ran)
        #expect(invocation.result.isError)
        #expect(invocation.text == ToolGate.deniedText(toolName: "files__delete", reason: "the user said no"))
        #expect(invocation.decision?.decider == .user)
    }

    @Test("A denied call is journaled as finished, never started")
    func deniedCallIsJournaled() async {
        let ledger = InMemoryToolCallLedger()
        let gate = ToolGate(mode: .never)
        let pipeline = ToolInvocationPipeline(scope: ToolCallScope(threadId: "t", runId: "r", ledger: ledger, gate: gate))
        _ = await pipeline.invoke(Self.call("files__delete"), effect: .destructive) { .text("deleted") }

        let records = await ledger.open(threadId: "t")
        #expect(records.map(\.state) == [.finished])
        #expect(records.first?.isError == true)
    }

    @Test("An agent with a gate runs allowed calls, answers denied ones, and asks no model")
    func agentGatesItsCalls() async throws {
        let ran = Names()
        let tool = { (name: String, effect: ToolEffect) in
            AnyTool(definition: ToolDefinition(
                name: name,
                description: name,
                inputSchema: .object(properties: [:], required: []),
                effect: effect
            )) { _, _ in
                ran.append(name)
                return ["ok": true]
            }
        }
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "weather", arguments: [:]),
            .toolCall(id: "c2", name: "files__delete", arguments: [:]),
            .text("I checked the weather; deleting needs your approval."),
        ])
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [tool("weather", .readOnly), tool("files__delete", .destructive)],
            threadId: "t",
            toolGate: ToolGate(mode: .auto)
        ))
        var answer = ""
        for try await event in agent.stream(.message(.user("Weather, then delete drafts"))) {
            if case let .textDelta(text) = event {
                answer += text
            }
        }

        #expect(ran.values == ["weather"])
        #expect(!answer.isEmpty)
        #expect(provider.invocations.count == 3)
        let lastRequest = provider.invocations.last?.messages ?? []
        #expect(lastRequest.contains { $0.textContent.contains("needs the user's approval") })
    }

    @Test("MCP hints map to effects the way MCP defines them")
    func mcpHintsMapToEffects() {
        #expect(ToolEffect.fromHints(readOnly: true, destructive: nil) == .readOnly)
        #expect(ToolEffect.fromHints(readOnly: nil, destructive: false) == .sideEffecting)
        #expect(ToolEffect.fromHints(readOnly: false, destructive: nil) == .destructive)
        #expect(ToolEffect.fromHints(readOnly: nil, destructive: nil) == .destructive)
    }

    // MARK: Private

    private final class Names: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []

        var values: [String] {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.names
        }

        func append(_ name: String) {
            self.lock.lock()
            self.names.append(name)
            self.lock.unlock()
        }
    }

    private static func call(_ name: String) -> ToolCall {
        ToolCall(id: UUID().uuidString, name: name, arguments: .object([:]))
    }
}
