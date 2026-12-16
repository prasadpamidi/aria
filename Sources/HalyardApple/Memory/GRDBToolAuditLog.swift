#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import GRDB
    import Halyard

    // MARK: - GRDBToolAuditLog

    /// A `ToolAuditLog` backed by GRDB / SQLite, in the same file as the
    /// thread's history (G5). Rows are never deleted by the harness; an
    /// app removes a thread's rows with `delete(threadId:)` when the user
    /// deletes the thread.
    public struct GRDBToolAuditLog: ToolAuditLog {
        // MARK: Lifecycle

        public init(dbQueue: DatabaseQueue) {
            self.dbQueue = dbQueue
        }

        // MARK: Public

        public func append(_ record: ToolAuditRecord) async throws {
            guard let json = try String(bytes: JSONEncoder().encode(record), encoding: .utf8) else {
                throw EncodingError.invalidValue(
                    record,
                    EncodingError.Context(codingPath: [], debugDescription: "Record is not UTF-8")
                )
            }
            try await self.dbQueue.write { db in
                try db.execute(
                    sql: "INSERT INTO tool_audit (threadId, callId, runId, recordJSON) VALUES (?, ?, ?, ?)",
                    arguments: [record.threadId, record.callId, record.runId, json]
                )
            }
        }

        public func records(threadId: String) async throws -> [ToolAuditRecord] {
            let rows = try await self.dbQueue.read { db in
                try String.fetchAll(
                    db,
                    sql: "SELECT recordJSON FROM tool_audit WHERE threadId = ? ORDER BY rowId ASC",
                    arguments: [threadId]
                )
            }
            let decoder = JSONDecoder()
            return try rows.map { try decoder.decode(ToolAuditRecord.self, from: Data($0.utf8)) }
        }

        /// Remove a thread's rows, as when the user deletes the thread.
        public func delete(threadId: String) async throws {
            try await self.dbQueue.write { db in
                try db.execute(sql: "DELETE FROM tool_audit WHERE threadId = ?", arguments: [threadId])
            }
        }

        // MARK: Internal

        static func createTable(_ db: Database) throws {
            try db.create(table: "tool_audit") { table in
                table.autoIncrementedPrimaryKey("rowId")
                table.column("threadId", .text).notNull().indexed()
                table.column("callId", .text).notNull()
                table.column("runId", .text).notNull()
                table.column("recordJSON", .text).notNull()
            }
        }

        // MARK: Private

        private let dbQueue: DatabaseQueue
    }

#endif
