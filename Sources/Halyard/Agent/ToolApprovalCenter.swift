import Foundation

// MARK: - ToolApprovalCenter

/// Holds the calls a `ToolGate` is asking the user about until the app's
/// card answers them (G4).
///
/// Pass `approver` to `ToolGate(approver:)`. Each ask becomes a
/// `PendingToolApproval` that the app shows, as a card in the chat or as
/// a notification on the lock screen, and answers with
/// `answer(_:with:)`. The run waits for the answer, but not forever:
///
/// - an ask nobody answers within `timeout` ends as `.noAnswer`, so a
///   run the user walked away from finishes, and the call does not run;
/// - an ask whose run is cancelled ends the same way, and its card goes
///   away;
/// - an answer to a card that is no longer pending does nothing, so a
///   tap on a stale notification can't run a call from a run that has
///   moved on.
///
/// One center serves every thread; the app holds it for its lifetime.
public actor ToolApprovalCenter {
    // MARK: Lifecycle

    /// - Parameter timeout: How long an ask waits for the user. `nil`
    ///   waits until the run ends.
    public init(timeout: Duration? = .seconds(300)) {
        self.timeout = timeout
    }

    // MARK: Public

    public let timeout: Duration?

    /// The approver to hand a `ToolGate`.
    public nonisolated var approver: ToolApprover {
        { [self] request in await self.ask(request) }
    }

    /// The asks waiting for the user, oldest first.
    public var pending: [PendingToolApproval] {
        self.order.compactMap { self.waiting[$0]?.item }
    }

    /// The pending asks now, and again every time they change.
    public func updates() -> AsyncStream<[PendingToolApproval]> {
        let (stream, continuation) = AsyncStream<[PendingToolApproval]>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        self.observers[id] = continuation
        continuation.yield(self.pending)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    /// Answer the ask `id`. Returns whether it was still pending; an
    /// answer to one that timed out, was cancelled or was answered
    /// already does nothing.
    @discardableResult
    public func answer(_ id: UUID, with approval: ToolApproval) -> Bool {
        self.resolve(id, with: approval)
    }

    /// Answer every pending ask on `threadId` the same way, as when the
    /// user leaves or deletes the thread.
    public func answerAll(threadId: String, with approval: ToolApproval) {
        for item in self.pending where item.request.threadId == threadId {
            self.resolve(item.id, with: approval)
        }
    }

    // MARK: Internal

    func ask(_ request: ToolApprovalRequest) async -> ToolApproval {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.register(id, request: request, continuation: continuation)
            }
        } onCancel: {
            Task { await self.resolve(id, with: .noAnswer) }
        }
    }

    // MARK: Private

    private struct Waiting {
        let item: PendingToolApproval
        let continuation: CheckedContinuation<ToolApproval, Never>
        let expiry: Task<Void, Never>?
    }

    private var waiting: [UUID: Waiting] = [:]
    private var order: [UUID] = []
    private var observers: [UUID: AsyncStream<[PendingToolApproval]>.Continuation] = [:]

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }

    private func register(
        _ id: UUID,
        request: ToolApprovalRequest,
        continuation: CheckedContinuation<ToolApproval, Never>
    ) {
        let now = Date()
        let expiry = self.timeout.map { timeout in
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else {
                    return
                }
                await self?.resolve(id, with: .noAnswer)
            }
        }
        let expiresAt = self.timeout.map { now.addingTimeInterval(Self.seconds($0)) }
        self.waiting[id] = Waiting(
            item: PendingToolApproval(id: id, request: request, askedAt: now, expiresAt: expiresAt),
            continuation: continuation,
            expiry: expiry
        )
        self.order.append(id)
        self.publish()
    }

    @discardableResult
    private func resolve(_ id: UUID, with approval: ToolApproval) -> Bool {
        guard let entry = self.waiting.removeValue(forKey: id) else {
            return false
        }
        self.order.removeAll { $0 == id }
        entry.expiry?.cancel()
        entry.continuation.resume(returning: approval)
        self.publish()
        return true
    }

    private func publish() {
        let pending = self.pending
        for observer in self.observers.values {
            observer.yield(pending)
        }
    }

    private func removeObserver(_ id: UUID) {
        self.observers[id] = nil
    }
}

// MARK: - PendingToolApproval

/// One call waiting for the user's answer: what an approval card shows.
public struct PendingToolApproval: Sendable, Identifiable {
    // MARK: Lifecycle

    public init(id: UUID, request: ToolApprovalRequest, askedAt: Date, expiresAt: Date?) {
        self.id = id
        self.request = request
        self.askedAt = askedAt
        self.expiresAt = expiresAt
    }

    // MARK: Public

    /// Pass to `ToolApprovalCenter.answer(_:with:)`; also a stable
    /// notification identifier.
    public let id: UUID
    public let request: ToolApprovalRequest
    public let askedAt: Date
    /// When the ask ends unanswered, if it has a timeout.
    public let expiresAt: Date?
}
