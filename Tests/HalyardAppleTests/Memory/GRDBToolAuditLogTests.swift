#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import XCTest
    @testable import Halyard
    @testable import HalyardApple

    /// G5 on SQLite: audit rows are kept in order per thread, survive a
    /// relaunch, and go with the thread.
    final class GRDBToolAuditLogTests: XCTestCase {
        func testRowsPersistInOrderAndDeleteWithTheThread() async throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("halyard-audit-\(UUID().uuidString).sqlite")
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let log = try GRDBStorage(url: url).toolAudit
                try await log.append(Self.record("c1", thread: "t"))
                try await log.append(Self.record("c2", thread: "other"))
                try await log.append(Self.record("c3", thread: "t"))
            }
            let log = try GRDBStorage(url: url).toolAudit
            let rows = try await log.records(threadId: "t")
            XCTAssertEqual(rows.map(\.callId), ["c1", "c3"])
            XCTAssertEqual(rows.first, Self.record("c1", thread: "t"))
            try await log.delete(threadId: "t")
            let afterDelete = try await log.records(threadId: "t")
            XCTAssertTrue(afterDelete.isEmpty)
            let other = try await log.records(threadId: "other")
            XCTAssertEqual(other.count, 1)
        }

        private static func record(_ callId: String, thread: String) -> ToolAuditRecord {
            ToolAuditRecord(
                callId: callId,
                threadId: thread,
                runId: "r",
                toolName: "mail__send_email",
                arguments: .object(["to": .string("ana@example.com")]),
                effect: .destructive,
                decision: ToolGate.Decision(allowed: true, decider: .user, reason: "the user allowed it"),
                outcome: .succeeded,
                startedAt: Date(timeIntervalSince1970: 1_000),
                durationMs: 12,
                resultCharacters: 4
            )
        }
    }

#endif
