@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - ApprovalInboxTests

/// H7: an unattended run never approves a call itself. The call is
/// parked in the inbox, the turn waits, and the user's answer resumes it.
@Suite("Unattended runs park calls for the user")
struct ApprovalInboxTests {
    // MARK: Internal

    @Test("H7: a side-effecting call parks, the turn waits, and the answer resumes it once")
    func parkThenResume() async throws {
        let effects = Effects()
        let inbox = ApprovalInbox()
        let model = MockLLMProvider(scenes: [
            Self.send(id: "c1", to: "ana"),
            Self.send(id: "c2", to: "ana"),
            .text("Sent it to Ana."),
        ])
        let session = Self.session(provider: model, effects: effects, inbox: inbox)
        let turn = Task { try await Self.answer(session.send(.user("Email Ana the plan."))) }

        try await Self.waitUntil { await session.state().hasCutTurn }
        let parked = try await inbox.pending()
        #expect(parked.count == 1)
        #expect(parked.first?.call.name == "mail__send")
        #expect(effects.count == 0)
        #expect(model.invocations.count == 1)

        try await inbox.answer(#require(parked.first).id, with: .allowOnce)
        await session.wake()
        #expect(try await turn.value.hasSuffix("Sent it to Ana."))
        #expect(effects.count == 1)
        #expect(try await inbox.pending().isEmpty)
        #expect(try await inbox.all().first?.used == true)
    }

    @Test("A denied call stays unrun and the model hears why")
    func denyResumes() async throws {
        let effects = Effects()
        let inbox = ApprovalInbox()
        let model = MockLLMProvider(scenes: [
            Self.send(id: "c1", to: "ana"),
            Self.send(id: "c2", to: "ana"),
            .text("I didn't send it."),
        ])
        let session = Self.session(provider: model, effects: effects, inbox: inbox)
        let turn = Task { try await Self.answer(session.send(.user("Email Ana."))) }
        try await Self.waitUntil { await session.state().hasCutTurn }
        try await inbox.answer(#require(inbox.pending().first).id, with: .deny(reason: "not now"))
        await session.wake()
        #expect(try await turn.value.hasSuffix("I didn't send it."))
        #expect(effects.count == 0)
        let denied = try #require(model.invocations.last).messages.last { $0.role == .tool }
        #expect(denied?.textContent.contains("not now") == true)
    }

    @Test("Parked calls survive a relaunch; the answer finishes the cut turn")
    func survivesRelaunch() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("inbox-\(UUID().uuidString)/parked.json")
        let effects = Effects()
        let history = InMemoryChatHistory()
        let away = Self.session(
            provider: MockLLMProvider(scenes: [Self.send(id: "c1", to: "ana")]),
            effects: effects,
            inbox: ApprovalInbox(store: FileParkedApprovalStore(url: url)),
            history: history
        )
        let turn = Task { try? await Self.answer(away.send(.user("Email Ana."))) }
        try await Self.waitUntil { await away.state().hasCutTurn }
        // The app is killed while the call waits.
        turn.cancel()
        _ = await turn.value

        let inbox = ApprovalInbox(store: FileParkedApprovalStore(url: url))
        let parked = try #require(try await inbox.pending().first)
        try await inbox.answer(parked.id, with: .allowOnce)
        let model = MockLLMProvider(scenes: [Self.send(id: "c2", to: "ana"), .text("Sent.")])
        let session = Self.session(provider: model, effects: effects, inbox: inbox, history: history)
        #expect(await session.state().awaitsReply)
        #expect(try await Self.answer(session.finishCutTurn()) == "Sent.")
        #expect(effects.count == 1)
    }

    @Test("An answer covers that exact call: other arguments park again")
    func answerIsForTheExactCall() async throws {
        let inbox = ApprovalInbox()
        let first = ToolApprovalRequest(
            call: ToolCall(id: "c1", name: "mail__send", arguments: ["to": "ana"]),
            effect: .sideEffecting,
            threadId: "t"
        )
        #expect(await inbox.decide(first) == .parked)
        #expect(await inbox.decide(first) == .parked)
        #expect(try await inbox.pending().count == 1)
        try await inbox.answer(#require(inbox.pending().first).id, with: .allowOnce)

        let other = ToolApprovalRequest(
            call: ToolCall(id: "c2", name: "mail__send", arguments: ["to": "bo"]),
            effect: .sideEffecting,
            threadId: "t"
        )
        #expect(await inbox.decide(other) == .parked)
        let again = ToolApprovalRequest(
            call: ToolCall(id: "c3", name: "mail__send", arguments: ["to": "ana"]),
            effect: .sideEffecting,
            threadId: "t"
        )
        #expect(await inbox.decide(again) == .allowOnce)
        // Used once: the next identical call parks again.
        #expect(await inbox.decide(again) == .parked)
    }

    @Test("Without a session the call is parked and the turn goes on")
    func plainAgentParks() async throws {
        let effects = Effects()
        let inbox = ApprovalInbox()
        let model = MockLLMProvider(scenes: [Self.send(id: "c1", to: "ana"), .text("I've asked you first.")])
        let agent = Agent(config: AgentConfig(
            provider: model,
            tools: [Self.mailTool(effects)],
            threadId: "t",
            toolGate: ToolGate(mode: .auto, approver: inbox.approver)
        ))
        #expect(try await Self.answer(agent.stream(.message(.user("Email Ana.")))) == "I've asked you first.")
        #expect(effects.count == 0)
        #expect(try await inbox.pending().count == 1)
        let parkedText = try #require(model.invocations.last).messages.last { $0.role == .tool }?.textContent
        #expect(parkedText == ToolGate.parkedText(toolName: "mail__send"))
    }

    // MARK: Private

    private static func send(id: String, to: String) -> MockLLMProvider.Scene {
        .toolCall(id: id, name: "mail__send", arguments: ["to": .string(to)])
    }

    private static func mailTool(_ effects: Effects) -> AnyTool {
        AnyTool(definition: ToolDefinition(
            name: "mail__send",
            description: "Send an email.",
            inputSchema: .object(properties: ["to": .string()], required: ["to"]),
            effect: .sideEffecting
        )) { _, _ in
            effects.increment()
            return .object(["sent": .bool(true)])
        }
    }

    private static func session(
        provider: any LLMProvider,
        effects: Effects,
        inbox: ApprovalInbox,
        history: InMemoryChatHistory = InMemoryChatHistory()
    ) -> Session {
        Session(
            parts: SessionParts(
                threadId: "t",
                history: history,
                toolCallLedger: InMemoryToolCallLedger(),
                inbox: inbox
            ),
            provider: provider,
            tools: [Self.mailTool(effects)],
            blueprint: .standard(StandardSessionOptions(gateMode: .auto))
        )
    }

    private static func answer(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async throws -> String {
        var text = ""
        for try await event in stream {
            if case let .textDelta(delta) = event {
                text += delta
            }
        }
        return text
    }

    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out")
    }
}

private final class Effects: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        self.lock.withLock { self.value }
    }

    func increment() {
        self.lock.withLock { self.value += 1 }
    }
}
