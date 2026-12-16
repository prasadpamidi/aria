#if canImport(Foundation) && (os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS))

    import Foundation
    import XCTest
    @testable import Halyard
    @testable import HalyardApple
    import HalyardTesting

    /// G2 on SQLite: the ledger survives the app being killed, because
    /// the next launch opens a new `GRDBStorage` on the same file.
    final class GRDBToolCallLedgerTests: XCTestCase {
        func testUpsertKeepsOrderAndCloseByRun() async throws {
            let ledger = try GRDBStorage().toolCallLedger
            try await ledger.write(Self.record("c1", run: "r1", state: .pending))
            try await ledger.write(Self.record("c2", run: "r1", state: .pending))
            try await ledger.write(Self.record("c1", run: "r1", state: .finished, result: "sent"))
            try await ledger.write(Self.record("c3", run: "r2", state: .started))

            let open = try await ledger.open(threadId: "t")
            XCTAssertEqual(open.map(\.callId), ["c1", "c2", "c3"])
            XCTAssertEqual(open.first?.state, .finished)
            XCTAssertEqual(open.first?.resultText, "sent")

            try await ledger.close(threadId: "t", runId: "r1")
            let afterRunClosed = try await ledger.open(threadId: "t")
            XCTAssertEqual(afterRunClosed.map(\.callId), ["c3"])
            try await ledger.close(threadId: "t", runId: nil)
            let afterAllClosed = try await ledger.open(threadId: "t")
            XCTAssertTrue(afterAllClosed.isEmpty)
        }

        func testKilledMidCallIsRestoredAfterReopen() async throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("halyard-ledger-\(UUID().uuidString).sqlite")
            defer { try? FileManager.default.removeItem(at: url) }
            let sent = Counter()

            // First launch: the email goes out, then the app dies while
            // the tool is still running.
            do {
                let storage = try GRDBStorage(url: url)
                let agent = Self.agent(storage: storage, sent: sent, hangs: true, callId: "c1")
                let task = Task {
                    for try await _ in agent.stream(.message(.user("Email Ana"))) {}
                }
                while sent.value == 0 {
                    try await Task.sleep(for: .milliseconds(5))
                }
                task.cancel()
                _ = try? await task.value
            }

            // Relaunch: a new storage on the same file, a model that
            // asks for the email again.
            let storage = try GRDBStorage(url: url)
            let leftOpen = try await storage.toolCallLedger.open(threadId: "t")
            XCTAssertEqual(leftOpen.map(\.state), [.started])
            let agent = Self.agent(storage: storage, sent: sent, hangs: false, callId: "c2")
            for try await _ in agent.stream(.message(.user("Email Ana"))) {}

            XCTAssertEqual(sent.value, 1)
            let unknown = ToolCallRecord.unknownOutcomeText(toolName: "send_email")
            let saved = try await storage.chatHistory.messages(threadId: "t")
            XCTAssertEqual(saved.filter { $0.role == .tool && $0.textContent == unknown }.count, 2)
            let stillOpen = try await storage.toolCallLedger.open(threadId: "t")
            XCTAssertTrue(stillOpen.isEmpty)
        }

        // MARK: Private

        private final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0

            var value: Int {
                self.lock.lock()
                defer { self.lock.unlock() }
                return self.count
            }

            func increment() {
                self.lock.lock()
                self.count += 1
                self.lock.unlock()
            }
        }

        private static func record(
            _ callId: String,
            run: String,
            state: ToolCallState,
            result: String? = nil
        ) -> ToolCallRecord {
            ToolCallRecord(
                callId: callId,
                threadId: "t",
                runId: run,
                toolName: "send_email",
                arguments: ["to": "ana@example.com"],
                state: state,
                resultText: result
            )
        }

        private static func agent(storage: GRDBStorage, sent: Counter, hangs: Bool, callId: String) -> Agent {
            let tool = AnyTool(definition: ToolDefinition(
                name: "send_email",
                description: "Send an email.",
                inputSchema: .object(properties: ["to": .string(description: "Recipient")], required: ["to"])
            )) { _, _ in
                sent.increment()
                if hangs {
                    try await Task.sleep(for: .seconds(30))
                }
                return ["sent": true]
            }
            return Agent(config: AgentConfig(
                provider: MockLLMProvider(scenes: [
                    .toolCall(id: callId, name: "send_email", arguments: ["to": "ana@example.com"]),
                    .text("Done."),
                ]),
                tools: [tool],
                threadId: "t",
                middleware: [HistoryMiddleware(history: storage.chatHistory, toolCallLedger: storage.toolCallLedger)],
                toolCallLedger: storage.toolCallLedger
            ))
        }
    }

#endif
