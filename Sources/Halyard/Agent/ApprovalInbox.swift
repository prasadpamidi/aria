import Foundation

// MARK: - ApprovalInbox

/// Where an unattended run leaves the calls it needs approval for (H7,
/// OW9). Think of a Brief, a scheduled agent or a workflow running in a
/// background task, with nobody looking at the screen.
///
/// Pass `approver` to the run's `ToolGate`, or set
/// `SessionParts.inbox`. A call the gate would ask about is never
/// approved by the run itself:
///
/// - it is **parked**: saved in the inbox (`pending`), the call does not
///   run, and a `Session` turn stops after the current step and waits,
///   as it does in the background (H3). The app posts a notification for
///   each new parked call (`updates()`);
/// - the user answers from the notification or the app's list
///   (`answer(_:with:)`). Then the app resumes the turn with
///   `Session.wake()`, or `Session.finishCutTurn()` after a relaunch;
/// - the resumed run calls the tool again. The gate finds the user's
///   answer for that exact call (same thread, tool and arguments) and
///   uses it once. A call with other arguments is parked again.
///
/// Parked calls outlive the process when the store does
/// (`FileParkedApprovalStore`).
public actor ApprovalInbox {
    // MARK: Lifecycle

    public init(store: any ParkedApprovalStore = InMemoryParkedApprovalStore()) {
        self.store = store
    }

    // MARK: Public

    /// The approver for an unattended run's `ToolGate`. It never waits
    /// and never approves on its own.
    public nonisolated var approver: ToolApprover {
        { [self] request in await self.decide(request) }
    }

    /// Calls waiting for the user, oldest first; on `threadId` only when
    /// given.
    public func pending(threadId: String? = nil) async throws -> [ParkedApproval] {
        try await self.store.load().filter { $0.answer == nil && (threadId == nil || $0.threadId == threadId) }
    }

    /// Everything in the inbox, answered or not, oldest first.
    public func all() async throws -> [ParkedApproval] {
        try await self.store.load()
    }

    /// The pending calls now, and again whenever they change.
    public func updates() -> AsyncStream<[ParkedApproval]> {
        let (stream, continuation) = AsyncStream<[ParkedApproval]>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        self.observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        Task { await self.publish() }
        return stream
    }

    /// The user's answer to the parked call `id`. Returns the call, or nil
    /// when it isn't waiting any more. `.noAnswer` and `.parked` change
    /// nothing.
    @discardableResult
    public func answer(_ id: UUID, with approval: ToolApproval) async throws -> ParkedApproval? {
        let answer: ParkedApproval.Answer
        switch approval {
        case .allowOnce:
            answer = .allowOnce
        case .allowForThread:
            answer = .allowForThread
        case let .deny(reason):
            answer = .deny(reason: reason)
        case .noAnswer, .parked:
            return nil
        }
        var items = try await self.store.load()
        guard let index = items.firstIndex(where: { $0.id == id && $0.answer == nil }) else {
            return nil
        }
        items[index].answer = answer
        items[index].answeredAt = Date()
        try await self.store.save(items)
        await self.publish()
        return items[index]
    }

    /// Removes answered calls that have been used, and anything older
    /// than `age`.
    public func prune(olderThan age: Duration? = nil) async throws {
        let cutoff = age.map { Date().addingTimeInterval(-Double($0.components.seconds)) }
        let kept = try await self.store.load().filter { item in
            if item.used {
                return false
            }
            if let cutoff, item.parkedAt < cutoff {
                return false
            }
            return true
        }
        try await self.store.save(kept)
        await self.publish()
    }

    // MARK: Internal

    func decide(_ request: ToolApprovalRequest) async -> ToolApproval {
        do {
            var items = try await self.store.load()
            let key = ParkedApproval.key(threadId: request.threadId, call: request.call)
            // The user's answer to this exact call, used once.
            if let index = items.firstIndex(where: { $0.key == key && $0.answer != nil && !$0.used }) {
                items[index].used = true
                try await self.store.save(items)
                switch items[index].answer {
                case .allowOnce:
                    return .allowOnce
                case .allowForThread:
                    return .allowForThread
                case let .deny(reason):
                    return .deny(reason: reason)
                case .none:
                    break
                }
            }
            if !items.contains(where: { $0.key == key && $0.answer == nil }) {
                items.append(ParkedApproval(request: request))
                try await self.store.save(items)
                await self.publish()
            }
        } catch {
            // A store that can't save can't keep the ask: the call is
            // still not run.
            return .noAnswer
        }
        // Stop the turn after this step; it waits for the answer (H3).
        TurnStop.current?.request()
        return .parked
    }

    // MARK: Private

    private let store: any ParkedApprovalStore
    private var observers: [UUID: AsyncStream<[ParkedApproval]>.Continuation] = [:]

    private func publish() async {
        let pending = await (try? self.pending()) ?? []
        for observer in self.observers.values {
            observer.yield(pending)
        }
    }

    private func removeObserver(_ id: UUID) {
        self.observers[id] = nil
    }
}

// MARK: - ParkedApproval

/// One call an unattended run left for the user.
public struct ParkedApproval: Sendable, Codable, Equatable, Identifiable {
    // MARK: Lifecycle

    init(request: ToolApprovalRequest, now: Date = Date()) {
        self.id = UUID()
        self.threadId = request.threadId
        self.call = request.call
        self.effect = request.effect
        self.reason = request.guardrailReason
        self.parkedAt = now
        self.key = Self.key(threadId: request.threadId, call: request.call)
    }

    // MARK: Public

    public enum Answer: Sendable, Codable, Equatable {
        case allowOnce
        case allowForThread
        case deny(reason: String?)
    }

    public let id: UUID
    public let threadId: String
    public let call: ToolCall
    public let effect: ToolEffect?
    /// Why a guardrail asked for approval, when one did.
    public let reason: String?
    public let parkedAt: Date
    public internal(set) var answer: Answer?
    public internal(set) var answeredAt: Date?
    /// The resumed run has used the answer.
    public internal(set) var used = false

    // MARK: Internal

    /// Thread, tool and arguments: the call the answer is for.
    let key: String

    static func key(threadId: String, call: ToolCall) -> String {
        let arguments = (try? call.arguments.canonicalData()).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return "\(threadId)\u{1F}\(call.name)\u{1F}\(arguments)"
    }
}

// MARK: - ParkedApprovalStore

/// Keeps an `ApprovalInbox`'s calls. The inbox reads and writes the whole
/// list: an inbox holds a handful of calls, not thousands.
public protocol ParkedApprovalStore: Sendable {
    func load() async throws -> [ParkedApproval]
    func save(_ items: [ParkedApproval]) async throws
}

// MARK: - InMemoryParkedApprovalStore

public actor InMemoryParkedApprovalStore: ParkedApprovalStore {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    public func load() -> [ParkedApproval] {
        self.items
    }

    public func save(_ items: [ParkedApproval]) {
        self.items = items
    }

    // MARK: Private

    private var items: [ParkedApproval] = []
}

// MARK: - FileParkedApprovalStore

/// Keeps the calls in a JSON file, so they survive the app being killed
/// between the park and the answer.
public actor FileParkedApprovalStore: ParkedApprovalStore {
    // MARK: Lifecycle

    public init(url: URL) {
        self.url = url
    }

    // MARK: Public

    public let url: URL

    public func load() throws -> [ParkedApproval] {
        guard FileManager.default.fileExists(atPath: self.url.path) else {
            return []
        }
        return try JSONDecoder().decode([ParkedApproval].self, from: Data(contentsOf: self.url))
    }

    public func save(_ items: [ParkedApproval]) throws {
        try FileManager.default.createDirectory(
            at: self.url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(items).write(to: self.url, options: .atomic)
    }
}
