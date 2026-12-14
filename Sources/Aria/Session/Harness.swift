import Foundation

// MARK: - SessionReference

/// Finds a session again (H1): keep it with the chat, in a URL, or in
/// a notification, and hand it back to the `Harness`.
public struct SessionReference: Sendable, Hashable, Codable {
    // MARK: Lifecycle

    public init(threadId: String) {
        self.threadId = threadId
    }

    // MARK: Public

    public let threadId: String
}

// MARK: - Harness

/// Hands out one `Session` per thread (H1).
///
/// Every caller that asks for a thread gets the same session, so the
/// chat screen, a notification action and a background task share one
/// summary cache, one grant store and one queue of turns, instead of
/// each building its own agent.
public actor Harness {
    // MARK: Lifecycle

    /// - Parameter makeSession: Builds the session for a thread the
    ///   first time it is asked for, usually over the app's stores.
    public init(makeSession: @escaping @Sendable (String) async -> Session) {
        self.makeSession = makeSession
    }

    // MARK: Public

    /// Threads with an open session.
    public var openThreads: [String] {
        Array(self.sessions.keys).sorted()
    }

    /// The thread's session, built on first use.
    public func session(threadId: String) async -> Session {
        if let session = self.sessions[threadId] {
            return session
        }
        if let building = self.building[threadId] {
            return await building.value
        }
        let build = Task { await self.makeSession(threadId) }
        self.building[threadId] = build
        let session = await build.value
        self.sessions[threadId] = session
        self.building[threadId] = nil
        return session
    }

    /// The session `reference` names.
    public func session(for reference: SessionReference) async -> Session {
        await self.session(threadId: reference.threadId)
    }

    /// Let the thread's session go: the next ask builds a new one over
    /// the same stores. Its saved history, ledger and grants stay where
    /// its parts keep them.
    public func close(threadId: String) {
        self.sessions[threadId] = nil
    }

    // MARK: Private

    private let makeSession: @Sendable (String) async -> Session
    private var sessions: [String: Session] = [:]
    private var building: [String: Task<Session, Never>] = [:]
}
