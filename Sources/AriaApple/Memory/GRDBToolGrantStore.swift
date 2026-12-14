#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Aria
    import Foundation
    import GRDB

    // MARK: - GRDBToolGrantStore

    /// A `ToolGrantStore` backed by GRDB / SQLite, in the same file as
    /// the thread's history (G4).
    ///
    /// A tool the user allowed for a conversation stays allowed after the
    /// app is relaunched, and Settings can list and revoke every grant.
    public struct GRDBToolGrantStore: ToolGrantStore {
        // MARK: Lifecycle

        public init(dbQueue: DatabaseQueue) {
            self.dbQueue = dbQueue
        }

        // MARK: Public

        public func isGranted(toolName: String, threadId: String) async throws -> Bool {
            try await self.dbQueue.read { db in
                try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM tool_grants WHERE threadId = ? AND toolName = ?)",
                    arguments: [threadId, toolName]
                ) ?? false
            }
        }

        public func grant(toolName: String, threadId: String) async throws {
            let now = Date().timeIntervalSince1970
            try await self.dbQueue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO tool_grants (threadId, toolName, grantedAt) VALUES (?, ?, ?)
                    ON CONFLICT(threadId, toolName) DO NOTHING
                    """,
                    arguments: [threadId, toolName, now]
                )
            }
        }

        public func revoke(toolName: String, threadId: String) async throws {
            try await self.dbQueue.write { db in
                try db.execute(
                    sql: "DELETE FROM tool_grants WHERE threadId = ? AND toolName = ?",
                    arguments: [threadId, toolName]
                )
            }
        }

        public func grants(threadId: String?) async throws -> [ToolGrant] {
            try await self.dbQueue.read { db in
                let rows: [Row] = try Row.fetchAll(
                    db,
                    sql: "SELECT * FROM tool_grants WHERE ? IS NULL OR threadId = ? ORDER BY rowId ASC",
                    arguments: [threadId, threadId]
                )
                return rows.map { row in
                    ToolGrant(
                        toolName: row["toolName"],
                        threadId: row["threadId"],
                        grantedAt: Date(timeIntervalSince1970: row["grantedAt"])
                    )
                }
            }
        }

        // MARK: Internal

        static func createTable(_ db: Database) throws {
            try db.create(table: "tool_grants") { table in
                table.autoIncrementedPrimaryKey("rowId")
                table.column("threadId", .text).notNull()
                table.column("toolName", .text).notNull()
                table.column("grantedAt", .double).notNull()
                table.uniqueKey(["threadId", "toolName"])
            }
        }

        // MARK: Private

        private let dbQueue: DatabaseQueue
    }

#endif
