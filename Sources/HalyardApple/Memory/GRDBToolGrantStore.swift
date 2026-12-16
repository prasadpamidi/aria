#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import GRDB
    import Halyard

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

        public func grant(for toolName: String, threadId: String) async throws -> ToolGrant? {
            try await self.dbQueue.read { db in
                try Row.fetchOne(
                    db,
                    sql: "SELECT * FROM tool_grants WHERE threadId = ? AND toolName = ?",
                    arguments: [threadId, toolName]
                ).map(Self.grant(from:))
            }
        }

        public func grant(toolName: String, threadId: String, descriptorHash: String?) async throws {
            let now = Date().timeIntervalSince1970
            try await self.dbQueue.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO tool_grants (threadId, toolName, grantedAt, descriptorHash) VALUES (?, ?, ?, ?)
                    ON CONFLICT(threadId, toolName) DO UPDATE SET
                        grantedAt = excluded.grantedAt,
                        descriptorHash = excluded.descriptorHash
                    """,
                    arguments: [threadId, toolName, now, descriptorHash]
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
                return rows.map(Self.grant(from:))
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

        /// G6: a grant remembers the descriptor it was given for.
        static func addDescriptorHash(_ db: Database) throws {
            try db.alter(table: "tool_grants") { table in
                table.add(column: "descriptorHash", .text)
            }
        }

        // MARK: Private

        private let dbQueue: DatabaseQueue

        private static func grant(from row: Row) -> ToolGrant {
            ToolGrant(
                toolName: row["toolName"],
                threadId: row["threadId"],
                grantedAt: Date(timeIntervalSince1970: row["grantedAt"]),
                descriptorHash: row["descriptorHash"]
            )
        }
    }

#endif
