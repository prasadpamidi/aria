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
///
/// A phone with many chats should not hold a session for each (H1d):
/// with `maxOpenSessions`, opening one more lets the least recently
/// used *idle* sessions go, and `closeIdle(keeping:)` does the same on
/// demand (a memory warning, the app going to the background). A
/// session is idle when no turn runs or waits, it is not stopped for
/// the background, holds no cut turn and no approval card. A session
/// let go is rebuilt from its stores the next time it is asked for, so
/// ask the harness again rather than keeping a session for long.
public actor Harness {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - maxOpenSessions: Sessions held at most, counting only those
    ///     that can be let go; `nil` keeps every session until `close`.
    ///   - makeSession: Builds the session for a thread the first time
    ///     it is asked for, usually over the app's stores.
    public init(
        maxOpenSessions: Int? = nil,
        makeSession: @escaping @Sendable (String) async -> Session
    ) {
        self.maxOpenSessions = maxOpenSessions.map { max(1, $0) }
        self.makeSession = makeSession
    }

    // MARK: Public

    /// Threads with an open session.
    public var openThreads: [String] {
        Array(self.sessions.keys).sorted()
    }

    /// The thread's session, built on first use.
    public func session(threadId: String) async -> Session {
        self.used(threadId)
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
        if let cap = self.maxOpenSessions, self.sessions.count > cap {
            await self.closeIdle(keeping: cap)
        }
        return session
    }

    /// Let idle sessions go, least recently used first, until at most
    /// `keeping` remain or none left is idle.
    /// - Returns: The threads let go.
    @discardableResult
    public func closeIdle(keeping: Int = 0) async -> [String] {
        var closed: [String] = []
        for threadId in self.recent where self.sessions.count > max(0, keeping) {
            guard let session = self.sessions[threadId], await Self.isIdle(session) else {
                continue
            }
            // Asked for again while this one was checked: keep it.
            guard self.sessions[threadId] === session else {
                continue
            }
            self.sessions[threadId] = nil
            closed.append(threadId)
        }
        self.recent.removeAll { closed.contains($0) }
        return closed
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
        self.recent.removeAll { $0 == threadId }
    }

    // MARK: Private

    private let maxOpenSessions: Int?
    private let makeSession: @Sendable (String) async -> Session
    /// Threads, least recently asked for first.
    private var recent: [String] = []

    private var sessions: [String: Session] = [:]
    private var building: [String: Task<Session, Never>] = [:]

    private static func isIdle(_ session: Session) async -> Bool {
        let state = await session.state()
        return !state.isRunning && !state.isSuspended && !state.hasCutTurn && state.pendingApprovals.isEmpty
    }

    private func used(_ threadId: String) {
        self.recent.removeAll { $0 == threadId }
        self.recent.append(threadId)
    }
}
