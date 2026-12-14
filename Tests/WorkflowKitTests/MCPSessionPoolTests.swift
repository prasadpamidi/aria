import Foundation
import Logging
import MCP
@testable import WorkflowKit
import XCTest
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - FakeMCPTransport

/// An in-process MCP server that answers the handshake, `tools/list`
/// and `tools/call`, and counts connections and calls: what the pool
/// decides (when to connect) cannot be seen against a live server.
actor FakeMCPTransport: Transport {
    // MARK: Lifecycle

    init(tally: Tally, failCalls: [Int: any Error] = [:]) {
        self.tally = tally
        self.failCalls = failCalls
    }

    // MARK: Internal

    /// Shared by every transport one factory makes, so a retry's new
    /// transport counts into the same tally.
    final class Tally: @unchecked Sendable {
        var connections: Int {
            self.lock.withLock { self.connected }
        }

        var calls: Int {
            self.lock.withLock { self.called }
        }

        func connect() {
            self.lock.withLock { self.connected += 1 }
        }

        func call() -> Int {
            self.lock.withLock {
                self.called += 1
                return self.called
            }
        }

        private let lock = NSLock()
        private var connected = 0
        private var called = 0
    }

    nonisolated var logger: Logger {
        Logger(label: "fake-mcp")
    }

    func connect() async throws {
        self.tally.connect()
    }

    func disconnect() async {
        self.continuation?.finish()
        self.continuation = nil
    }

    func send(_ data: Data) async throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = object["method"] as? String,
              let id = object["id"] else {
            return
        }
        let result: [String: Any]
        switch method {
        case "initialize":
            result = [
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "fake", "version": "1.0"],
            ]
        case "tools/list":
            let echo: [String: Any] = [
                "name": "echo",
                "description": "Echo input.",
                "inputSchema": ["type": "object"] as [String: Any],
            ]
            result = ["tools": [echo]]
        case "tools/call":
            let number = self.tally.call()
            if let failure = self.failCalls[number] {
                throw failure
            }
            result = ["content": [["type": "text", "text": "call \(number)"]]]
        default:
            result = [:]
        }
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        if let encoded = try? JSONSerialization.data(withJSONObject: response) {
            self.continuation?.yield(encoded)
        }
    }

    func receive() -> AsyncThrowingStream<Data, any Swift.Error> {
        AsyncThrowingStream { continuation in
            self.continuation = continuation
        }
    }

    // MARK: Private

    private let tally: Tally
    /// Call number (from 1, across transports) → the error its send
    /// throws, as the HTTP transport throws.
    private let failCalls: [Int: any Error]
    private var continuation: AsyncThrowingStream<Data, any Swift.Error>.Continuation?
}

// MARK: - MCPSessionPoolTests

/// D5: one MCP session per server, not one per call.
final class MCPSessionPoolTests: XCTestCase {
    // MARK: Internal

    /// Ten calls: ten handshakes before D5, one after.
    func testTenCallsOpenOneConnection() async throws {
        for pooled in [false, true] {
            let tally = FakeMCPTransport.Tally()
            let pool = MCPSessionPool()
            let client = Self.client(tally: tally, pool: pooled ? pool : nil)
            for index in 0..<10 {
                let text = try await client.callTool(name: "echo", arguments: [:])
                XCTAssertEqual(text, "call \(index + 1)")
            }
            XCTAssertEqual(tally.connections, pooled ? 1 : 10, pooled ? "pooled" : "per call")
            await pool.closeAll()
        }
    }

    /// Calls that arrive while the session is opening wait for it.
    func testConcurrentCallsShareTheOpeningSession() async throws {
        let tally = FakeMCPTransport.Tally()
        let pool = MCPSessionPool()
        let client = Self.client(tally: tally, pool: pool)
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask { try await client.callTool(name: "echo", arguments: [:]) }
            }
            for try await _ in group {}
        }
        XCTAssertEqual(tally.connections, 1)
        await pool.closeAll()
    }

    /// A new credential builds a new transport, so it gets a session
    /// of its own.
    func testEachCredentialHasItsOwnSession() async throws {
        let tally = FakeMCPTransport.Tally()
        let pool = MCPSessionPool()
        for token in ["a", "b", "a"] {
            let client = Self.client(tally: tally, pool: pool, credential: .bearer(token))
            _ = try await client.listTools()
        }
        XCTAssertEqual(tally.connections, 2)
        await pool.closeAll()
    }

    /// The server dropped the session: the call never ran, so it is
    /// sent once on a new session.
    func testExpiredSessionIsReopenedAndTheCallSentOnce() async throws {
        let tally = FakeMCPTransport.Tally()
        let pool = MCPSessionPool()
        let client = Self.client(tally: tally, pool: pool, failCalls: [2: MCP.MCPError.internalError("Session expired")])
        _ = try await client.callTool(name: "echo", arguments: [:])
        let text = try await client.callTool(name: "echo", arguments: [:])
        XCTAssertEqual(text, "call 3")
        XCTAssertEqual(tally.connections, 2)
        await pool.closeAll()
    }

    /// The connection was lost mid-call: the server may have run it, so
    /// a tool call is not sent again (G2), while a read is.
    func testLostConnectionRetriesReadsButNotCalls() async throws {
        let lost = MCP.MCPError.transportError(URLError(.networkConnectionLost))
        let tally = FakeMCPTransport.Tally()
        let pool = MCPSessionPool()
        let client = Self.client(tally: tally, pool: pool, failCalls: [1: lost])
        do {
            _ = try await client.callTool(name: "echo", arguments: [:])
            XCTFail("a call whose connection was lost must not be resent")
        } catch {
            XCTAssertEqual(tally.calls, 1)
        }
        XCTAssertTrue(MCPSessionPool.allows(.onConnectionFailure, after: lost))
        XCTAssertFalse(MCPSessionPool.allows(.ifNotSent, after: lost))
        XCTAssertTrue(MCPSessionPool.allows(.ifNotSent, after: URLError(.notConnectedToInternet)))
        XCTAssertFalse(MCPSessionPool.allows(.onConnectionFailure, after: MCP.MCPError.serverError(code: 1, message: "no")))
        // The broken session was dropped: the next call opens a new one.
        _ = try await client.callTool(name: "echo", arguments: [:])
        XCTAssertEqual(tally.connections, 2)
        await pool.closeAll()
    }

    /// An idle session is closed and the next call opens a new one.
    func testIdleSessionIsClosed() async throws {
        let tally = FakeMCPTransport.Tally()
        let pool = MCPSessionPool(idleTimeout: .milliseconds(20))
        let client = Self.client(tally: tally, pool: pool)
        _ = try await client.listTools()
        try await Task.sleep(for: .milliseconds(60))
        _ = try await client.listTools()
        XCTAssertEqual(tally.connections, 2)
        await pool.closeAll()
    }

    // MARK: Private

    private static func client(
        tally: FakeMCPTransport.Tally,
        pool: MCPSessionPool?,
        credential: MCPCredential? = nil,
        failCalls: [Int: any Error] = [:]
    ) -> MCPClient {
        MCPClient(
            serverURL: URL(string: "https://example.test/mcp")!,
            credential: credential,
            clientName: "test",
            clientVersion: "1.0",
            pool: pool,
            makeTransport: { FakeMCPTransport(tally: tally, failCalls: failCalls) }
        )
    }
}
