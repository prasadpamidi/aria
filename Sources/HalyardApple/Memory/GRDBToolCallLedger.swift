#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import GRDB
    import Halyard

    // MARK: - GRDBToolCallLedger

    /// A `ToolCallLedger` backed by GRDB / SQLite, in the same file as
    /// the thread's history (G2).
    ///
    /// A write returns once SQLite has committed it, so a call the
    /// pipeline runs after `write` is on disk before it starts: when
    /// jetsam or the user ends the app mid-call, the next launch finds
    /// the record. Records are stored whole as JSON, one row per call,
    /// and a closed record is deleted.
    public struct GRDBToolCallLedger: ToolCallLedger {
        // MARK: Lifecycle

        public init(dbQueue: DatabaseQueue) {
            self.dbQueue = dbQueue
        }

        // MARK: Public

        public func write(_ record: ToolCallRecord) async throws {
            guard let json = try String(bytes: JSONEncoder().encode(record), encoding: .utf8) else {
                throw EncodingError.invalidValue(
                    record,
                    EncodingError.Context(codingPath: [], debugDescription: "Record is not UTF-8")
                )
            }
            try await self.dbQueue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO tool_call_ledger (threadId, callId, runId, recordJSON)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(threadId, callId) DO UPDATE SET
                        runId = excluded.runId,
                        recordJSON = excluded.recordJSON
                    """,
                    arguments: [record.threadId, record.callId, record.runId, json]
                )
            }
        }

        public func open(threadId: String) async throws -> [ToolCallRecord] {
            let rows = try await self.dbQueue.read { db in
                try String.fetchAll(
                    db,
                    sql: "SELECT recordJSON FROM tool_call_ledger WHERE threadId = ? ORDER BY rowId ASC",
                    arguments: [threadId]
                )
            }
            let decoder = JSONDecoder()
            return try rows.map { try decoder.decode(ToolCallRecord.self, from: Data($0.utf8)) }
        }

        public func close(threadId: String, runId: String?) async throws {
            try await self.dbQueue.write { db in
                if let runId {
                    try db.execute(
                        sql: "DELETE FROM tool_call_ledger WHERE threadId = ? AND runId = ?",
                        arguments: [threadId, runId]
                    )
                } else {
                    try db.execute(
                        sql: "DELETE FROM tool_call_ledger WHERE threadId = ?",
                        arguments: [threadId]
                    )
                }
            }
        }

        // MARK: Internal

        static func createTable(_ db: Database) throws {
            try db.create(table: "tool_call_ledger") { table in
                table.autoIncrementedPrimaryKey("rowId")
                table.column("threadId", .text).notNull()
                table.column("callId", .text).notNull()
                table.column("runId", .text).notNull()
                table.column("recordJSON", .text).notNull()
                table.uniqueKey(["threadId", "callId"])
            }
        }

        // MARK: Private

        private let dbQueue: DatabaseQueue
    }

#endif
