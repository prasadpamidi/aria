#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import XCTest
    @testable import Halyard
    @testable import HalyardApple

    /// G4 on SQLite: a grant survives a relaunch, and Settings can list
    /// and revoke it.
    final class GRDBToolGrantStoreTests: XCTestCase {
        func testGrantListRevoke() async throws {
            let grants = try GRDBStorage().toolGrants
            try await grants.grant(toolName: "mail__send_email", threadId: "t1")
            try await grants.grant(toolName: "mail__send_email", threadId: "t1")
            try await grants.grant(toolName: "calendar__create_event", threadId: "t2")

            let granted = try await grants.isGranted(toolName: "mail__send_email", threadId: "t1")
            XCTAssertTrue(granted)
            let otherThread = try await grants.isGranted(toolName: "mail__send_email", threadId: "t2")
            XCTAssertFalse(otherThread)
            let all = try await grants.grants(threadId: nil)
            XCTAssertEqual(all.map(\.toolName), ["mail__send_email", "calendar__create_event"])
            let onT2 = try await grants.grants(threadId: "t2")
            XCTAssertEqual(onT2.map(\.toolName), ["calendar__create_event"])

            try await grants.revoke(toolName: "mail__send_email", threadId: "t1")
            let revoked = try await grants.isGranted(toolName: "mail__send_email", threadId: "t1")
            XCTAssertFalse(revoked)
        }

        func testGrantSurvivesRelaunchAndSkipsTheAsk() async throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("halyard-grants-\(UUID().uuidString).sqlite")
            defer { try? FileManager.default.removeItem(at: url) }
            let call = ToolCall(id: "c1", name: "mail__send_email", arguments: .object([:]))

            do {
                let gate = try ToolGate(grants: GRDBStorage(url: url).toolGrants) { _ in .allowForThread }
                let first = await gate.decide(call, effect: .destructive, threadId: "t")
                XCTAssertEqual(first.decider, .user)
            }

            let gate = try ToolGate(grants: GRDBStorage(url: url).toolGrants) { _ in
                XCTFail("asked again after a relaunch")
                return .deny(reason: nil)
            }
            let again = await gate.decide(call, effect: .destructive, threadId: "t")
            XCTAssertEqual(again.decider, .grant)
            XCTAssertTrue(again.allowed)
        }

        /// G6: the descriptor a grant was given for survives a relaunch,
        /// and a rewritten tool asks again.
        func testGrantKeepsItsDescriptor() async throws {
            let grants = try GRDBStorage().toolGrants
            try await grants.grant(toolName: "calendar", threadId: "t", descriptorHash: "aaaa")
            let stored = try await grants.grant(for: "calendar", threadId: "t")
            XCTAssertEqual(stored?.descriptorHash, "aaaa")

            let call = ToolCall(id: "c1", name: "calendar", arguments: .object([:]))
            let gate = ToolGate(grants: grants) { request in
                XCTAssertTrue(request.changedSinceGrant)
                return .allowForThread
            }
            let decision = await gate.decide(call, effect: .sideEffecting, descriptorHash: "bbbb", threadId: "t")
            XCTAssertEqual(decision.decider, .user)
            let rebound = try await grants.grant(for: "calendar", threadId: "t")
            XCTAssertEqual(rebound?.descriptorHash, "bbbb")
        }
    }

#endif
