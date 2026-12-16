@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - ToolApprovalCenterTests

/// G4: an approval card answers an ask the run waits on, and an ask no
/// one answers ends without running the call.
@Suite("The approval center holds asks until the user answers")
struct ToolApprovalCenterTests {
    // MARK: Internal

    @Test("A card answered later lets the call run")
    func answeredLaterRuns() async throws {
        let center = ToolApprovalCenter(timeout: .seconds(30))
        let gate = ToolGate(approver: center.approver)
        let decision = Task { await gate.decide(Self.call("mail__send_email"), effect: .destructive, threadId: "t") }

        let pending = try await Self.firstPending(in: center)
        #expect(pending.request.call.name == "mail__send_email")
        #expect(pending.expiresAt != nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await center.answer(pending.id, with: .allowOnce))

        let result = await decision.value
        #expect(result.allowed)
        #expect(result.decider == .user)
        #expect(await center.pending.isEmpty)
    }

    @Test("An ask no one answers times out as unanswered")
    func unansweredTimesOut() async {
        let center = ToolApprovalCenter(timeout: .milliseconds(100))
        let gate = ToolGate(approver: center.approver)
        let started = ContinuousClock.now
        let result = await gate.decide(Self.call("files__delete"), effect: .destructive, threadId: "t")
        #expect(!result.allowed)
        #expect(result.decider == .unanswered)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(await center.pending.isEmpty)
    }

    @Test("A cancelled run takes its card away, and a late tap runs nothing")
    func cancelledRunWithdrawsTheCard() async throws {
        let center = ToolApprovalCenter(timeout: nil)
        let gate = ToolGate(approver: center.approver)
        let decision = Task { await gate.decide(Self.call("mail__send_email"), effect: .destructive, threadId: "t") }
        let pending = try await Self.firstPending(in: center)

        decision.cancel()
        let result = await decision.value
        #expect(!result.allowed)
        #expect(result.decider == .unanswered)
        #expect(await center.pending.isEmpty)
        #expect(await !center.answer(pending.id, with: .allowOnce))
    }

    @Test("Observers see each ask appear and go")
    func updatesFollowPending() async throws {
        let center = ToolApprovalCenter(timeout: nil)
        var updates = await center.updates().makeAsyncIterator()
        #expect(await updates.next()?.isEmpty == true)

        let gate = ToolGate(approver: center.approver)
        let decision = Task { await gate.decide(Self.call("calendar"), effect: .sideEffecting, threadId: "t") }
        let shown = await updates.next()
        #expect(shown?.map(\.request.call.name) == ["calendar"])
        await center.answerAll(threadId: "t", with: .deny(reason: "left the chat"))
        #expect(await updates.next()?.isEmpty == true)
        let result = await decision.value
        #expect(result.reason == "left the chat")
    }

    @Test("A grant store lists grants for Settings and revokes them")
    func grantsAreListed() async {
        let grants = InMemoryToolGrantStore()
        await grants.grant(toolName: "mail", threadId: "t1", descriptorHash: nil)
        await grants.grant(toolName: "mail", threadId: "t1", descriptorHash: nil)
        await grants.grant(toolName: "calendar", threadId: "t2", descriptorHash: nil)
        #expect(await grants.grants(threadId: nil).map(\.toolName) == ["mail", "calendar"])
        #expect(await grants.grants(threadId: "t2").map(\.toolName) == ["calendar"])
        await grants.revoke(toolName: "mail", threadId: "t1")
        #expect(await grants.grants(threadId: "t1").isEmpty)
    }

    // MARK: Private

    private static func call(_ name: String) -> ToolCall {
        ToolCall(id: UUID().uuidString, name: name, arguments: .object([:]))
    }

    private static func firstPending(in center: ToolApprovalCenter) async throws -> PendingToolApproval {
        for _ in 0 ..< 400 {
            if let first = await center.pending.first {
                return first
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }
}
