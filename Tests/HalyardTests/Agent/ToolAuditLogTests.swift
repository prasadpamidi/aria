@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - ToolAuditLogTests

/// G5: every call the pipeline ends leaves one audit row saying who
/// allowed it and how it ended.
@Suite("The audit keeps every tool call")
struct ToolAuditLogTests {
    // MARK: Internal

    @Test("G5c: audit rows keep arguments redacted and bounded")
    func argumentsAreBounded() async throws {
        let audit = InMemoryToolAuditLog()
        let pipeline = ToolInvocationPipeline(
            timeout: .milliseconds(50),
            scope: ToolCallScope(threadId: "t", runId: "r", audit: audit)
        )
        let body = String(repeating: "Dear Sam, the plans changed. ", count: 40)
        let key = "sk-" + String(repeating: "a", count: 24)
        let call = ToolCall(
            id: "c1",
            name: "mail_send",
            arguments: ["to": "sam@example.com", "body": .string(body), "headers": ["auth": .string(key)], "count": 2]
        )
        _ = await pipeline.invoke(call, effect: .sideEffecting) { .text("sent") }

        let row = try #require(await audit.records(threadId: "t").first)
        guard case let .object(fields) = row.arguments, case let .string(kept)? = fields["body"],
              case let .object(headers)? = fields["headers"], case let .string(auth)? = headers["auth"] else {
            Issue.record("arguments lost their shape: \(row.arguments)")
            return
        }
        #expect(kept.count < 250 && kept.hasSuffix("(\(body.count) characters)"))
        #expect(!auth.contains(key))
        #expect(fields["to"] == "sam@example.com")
        #expect(fields["count"] == 2)
    }

    @Test("Each way a call ends is recorded with its decider")
    func outcomesAndDeciders() async throws {
        let audit = InMemoryToolAuditLog()
        let scope = ToolCallScope(
            threadId: "t",
            runId: "r",
            gate: ToolGate(mode: .only(["ok"])),
            audit: audit
        )
        let pipeline = ToolInvocationPipeline(timeout: .milliseconds(50), scope: scope)
        _ = await pipeline.invoke(Self.call("c1", "ok"), effect: .destructive) { .text("done") }
        _ = await pipeline.invoke(Self.call("c2", "delete"), effect: .destructive) { .text("never") }
        _ = await pipeline.invoke(Self.call("c3", "read"), effect: .readOnly) { throw Failure() }
        _ = await pipeline.invoke(Self.call("c4", "slow"), effect: .readOnly) {
            try await Task.sleep(for: .seconds(5))
            return .text("late")
        }

        let rows = await audit.records(threadId: "t")
        #expect(rows.map(\.callId) == ["c1", "c2", "c3", "c4"])
        #expect(rows.map(\.outcome) == [.succeeded, .denied, .failed, .timedOut])
        #expect(rows.map(\.decision.decider) == [.rule, .rule, .rule, .rule])
        #expect(rows[1].decision.allowed == false)
        #expect(rows[0].resultCharacters == 4)
        #expect(rows.allSatisfy { $0.runId == "r" && !$0.decision.reason.isEmpty })
    }

    @Test("Without a gate a call is recorded as allowed by the no-gate rule")
    func noGateIsARule() async {
        let audit = InMemoryToolAuditLog()
        let pipeline = ToolInvocationPipeline(scope: ToolCallScope(threadId: "t", runId: "r", audit: audit))
        _ = await pipeline.invoke(Self.call("c1", "mail"), effect: nil) { .text("sent") }
        let rows = await audit.records(threadId: "t")
        #expect(rows.count == 1)
        #expect(rows.first?.decision.allowed == true)
        #expect(rows.first?.decision.decider == .rule)
    }

    @Test("An agent with an audit records the calls its loop runs")
    func agentRecords() async throws {
        let audit = InMemoryToolAuditLog()
        let tool = AnyTool(definition: ToolDefinition(
            name: "weather",
            description: "weather",
            inputSchema: .object(properties: [:], required: []),
            effect: .readOnly
        )) { _, _ in ["ok": true] }
        let agent = Agent(config: AgentConfig(
            provider: MockLLMProvider(scenes: [
                .toolCall(id: "c1", name: "weather", arguments: [:]),
                .text("Clear."),
            ]),
            tools: [tool],
            threadId: "t",
            toolAudit: audit
        ))
        for try await _ in agent.stream(.message(.user("Weather?"))) {}
        let rows = await audit.records(threadId: "t")
        #expect(rows.map(\.toolName) == ["weather"])
        #expect(rows.first?.outcome == .succeeded)
    }

    @Test("A bundle with audit rows round-trips, and an old bundle still decodes")
    func bundleRoundTrips() throws {
        let row = ToolAuditRecord(
            callId: "c1",
            threadId: "t",
            runId: "r",
            toolName: "mail",
            arguments: .object(["to": .string("ana@example.com")]),
            effect: .destructive,
            decision: ToolGate.Decision(allowed: true, decider: .user, reason: "the user allowed it"),
            outcome: .succeeded,
            startedAt: Date(timeIntervalSince1970: 1_000),
            durationMs: 3,
            resultCharacters: 4
        )
        let bundle = SessionBundle(id: "b", createdAt: Date(timeIntervalSince1970: 0)).including(toolAudit: [row])
        let data = try JSONEncoder().encode(bundle)
        #expect(try JSONDecoder().decode(SessionBundle.self, from: data) == bundle)

        let old = SessionBundle(id: "old", createdAt: Date(timeIntervalSince1970: 0))
        let oldData = try JSONEncoder().encode(old)
        #expect(try JSONDecoder().decode(SessionBundle.self, from: oldData).toolAudit == nil)
    }

    // MARK: Private

    private struct Failure: Error { }

    private static func call(_ id: String, _ name: String) -> ToolCall {
        ToolCall(id: id, name: name, arguments: .object([:]))
    }
}
