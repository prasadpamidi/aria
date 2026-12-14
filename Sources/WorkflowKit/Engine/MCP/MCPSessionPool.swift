import Foundation
import MCP
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - MCPSessionKey

/// What makes two calls able to share one MCP session: the same
/// server, the same credential and the same client identity.
///
/// The credential is part of the key because its `Authorization` header
/// is built into the transport, so a refreshed token needs a new
/// session. It is held as a fingerprint so no secret sits in a key.
struct MCPSessionKey: Hashable {
    let endpoint: URL
    let credentialFingerprint: Int
    let clientName: String
    let clientVersion: String
}

// MARK: - MCPSessionPool

/// One connected MCP session per server, reused across calls (D5).
///
/// MCP is a stateful protocol: `initialize`, then any number of
/// requests, and Streamable HTTP carries an `Mcp-Session-Id` across
/// them. `MCPClient` used to connect and run the handshake for every
/// call and drop the session afterwards, so a turn calling three tools
/// paid three handshakes and a server keeping per-session state saw
/// three strangers. On a phone each handshake is a round trip on a
/// radio that may be slow or waking up.
///
/// A session idle for `idleTimeout` is closed, and `closeAll()` closes
/// everything when the app goes to the background, where an open
/// connection would be found dead on return anyway.
actor MCPSessionPool {
    // MARK: Lifecycle

    init(idleTimeout: Duration = .seconds(180)) {
        self.idleTimeout = idleTimeout
    }

    // MARK: Internal

    /// When a failed request may be sent again on a new session.
    enum Retry: Sendable {
        /// Never.
        case never
        /// Only when the request cannot have reached the server: the
        /// session had already closed, the server said the session
        /// expired (HTTP 404 on a known session), or the host could
        /// not be reached. For calls that may change something, which
        /// must not run twice (G2).
        case ifNotSent
        /// On any connection failure. For reads, such as `tools/list`.
        case onConnectionFailure
    }

    static let shared = MCPSessionPool()

    /// Connections opened since the pool was made.
    private(set) var connectionsOpened = 0

    /// Whether `error`, from a request run under `retry`, may be sent
    /// again on a new session.
    static func allows(_ retry: Retry, after error: any Error) -> Bool {
        switch retry {
        case .never:
            false
        case .ifNotSent:
            self.wasNotSent(error)
        case .onConnectionFailure:
            self.isConnectionFailure(error)
        }
    }

    /// Run `body` on the live session for `key`, opening one if there
    /// is none. A failure `retry` allows drops the session and runs
    /// `body` once more on a new one.
    func withClient<T: Sendable>(
        key: MCPSessionKey,
        retry: Retry,
        makeTransport: @escaping @Sendable () -> any Transport,
        body: @Sendable (Client) async throws -> T
    ) async throws -> T {
        self.closeIdle()
        do {
            return try await self.run(key: key, makeTransport: makeTransport, body: body)
        } catch {
            guard Self.allows(retry, after: error) else {
                if Self.isConnectionFailure(error) {
                    await self.drop(key)
                }
                throw error
            }
            await self.drop(key)
            return try await self.run(key: key, makeTransport: makeTransport, body: body)
        }
    }

    /// Close every session, as when the app goes to the background.
    func closeAll() async {
        let live = self.sessions.values
        self.sessions.removeAll()
        for session in live {
            if let client = try? await session.client.value {
                await client.disconnect()
            }
        }
    }

    /// Close the session for `key`, if there is one.
    func drop(_ key: MCPSessionKey) async {
        guard let session = self.sessions.removeValue(forKey: key) else {
            return
        }
        if let client = try? await session.client.value {
            await client.disconnect()
        }
    }

    // MARK: Private

    private struct Session {
        /// Shared by calls that arrive while the session is opening, so
        /// two calls at once still open one connection.
        let client: Task<Client, any Error>
        var lastUsed: ContinuousClock.Instant
    }

    private let idleTimeout: Duration
    private var sessions: [MCPSessionKey: Session] = [:]

    private static func isConnectionFailure(_ error: any Error) -> Bool {
        if self.wasNotSent(error) {
            return true
        }
        if let sdk = error as? MCP.MCPError, case .transportError = sdk {
            return true
        }
        return error is URLError
    }

    private static func wasNotSent(_ error: any Error) -> Bool {
        if let sdk = error as? MCP.MCPError {
            switch sdk {
            case .connectionClosed:
                return true
            case let .internalError(detail):
                return detail == "Session expired"
            case let .transportError(underlying):
                return Self.wasNotSent(underlying)
            default:
                return false
            }
        }
        if let url = error as? URLError {
            return [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet]
                .contains(url.code)
        }
        return false
    }

    private func run<T: Sendable>(
        key: MCPSessionKey,
        makeTransport: @escaping @Sendable () -> any Transport,
        body: @Sendable (Client) async throws -> T
    ) async throws -> T {
        let client = try await self.client(for: key, makeTransport: makeTransport)
        let value = try await body(client)
        self.sessions[key]?.lastUsed = .now
        return value
    }

    private func client(
        for key: MCPSessionKey,
        makeTransport: @escaping @Sendable () -> any Transport
    ) async throws -> Client {
        if let session = self.sessions[key] {
            return try await session.client.value
        }
        self.connectionsOpened += 1
        let opening = Task {
            let client = Client(name: key.clientName, version: key.clientVersion)
            _ = try await client.connect(transport: makeTransport())
            return client
        }
        self.sessions[key] = Session(client: opening, lastUsed: .now)
        do {
            return try await opening.value
        } catch {
            self.sessions[key] = nil
            throw error
        }
    }

    private func closeIdle() {
        let cutoff = ContinuousClock.now - self.idleTimeout
        let idle = self.sessions.filter { $0.value.lastUsed < cutoff }
        guard !idle.isEmpty else {
            return
        }
        for key in idle.keys {
            self.sessions.removeValue(forKey: key)
        }
        let opening = idle.values.map(\.client)
        Task {
            for task in opening {
                if let client = try? await task.value {
                    await client.disconnect()
                }
            }
        }
    }
}
