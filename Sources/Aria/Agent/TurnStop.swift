import Foundation

// MARK: - TurnStop

/// Asks a running turn to stop at its next safe point (H3).
///
/// An iPhone gives a backgrounded app no GPU: a model still generating
/// when the app leaves the screen must stop at a token boundary, and a
/// turn that waits for the system to kill the app loses the reply it
/// had started. A stop is the turn's way out that loses nothing:
///
/// - a model call stops at its next event, so no token is generated
///   after the stop is seen;
/// - a tool that is running is never cut: the stop waits for it to
///   report, so its result is kept, then stops before the next model
///   call (a tool the model runs itself, as FoundationModels does, is
///   counted by the `ToolInvocationPipeline` that runs it);
/// - every step that finished is already saved, and the calls of the
///   step that did not are in the ledger (G2).
///
/// The turn ends as a cancelled one. `Session.suspend(grace:)` binds
/// one around its turns, keeps the reply the cut step had streamed,
/// and finishes the turn on `wake()`; an app that runs `Agent` itself
/// binds one with `TurnStop.$current.withValue(_:operation:)` around
/// `stream(_:)`.
public final class TurnStop: @unchecked Sendable {
    // MARK: Lifecycle

    public init() { }

    // MARK: Public

    /// The stop the running turn answers to; read when the turn's
    /// agent and tool pipelines start.
    @TaskLocal public static var current: TurnStop?

    /// A stop was asked for and not cleared.
    public var isRequested: Bool {
        self.locked { self.requested }
    }

    /// Tools that started and have not reported.
    public var toolsRunning: Int {
        self.locked { self.running }
    }

    /// The turn should stop now: a stop was asked for and no tool is
    /// running.
    public var shouldStop: Bool {
        self.locked { self.requested && self.running == 0 }
    }

    /// Ask the turn to stop at its next safe point. Safe from any
    /// thread, so a callback that can't wait (the scene resigning
    /// active) can call it.
    public func request() {
        self.locked { self.requested = true }
    }

    /// Let turns run again.
    public func clear() {
        self.locked { self.requested = false }
    }

    // MARK: Internal

    /// Throws `CancellationError` when the turn should stop now.
    func checkpoint() throws {
        if self.shouldStop {
            throw CancellationError()
        }
    }

    /// Count a tool as running until `toolEnded()`.
    func toolStarted() {
        self.locked { self.running += 1 }
    }

    func toolEnded() {
        self.locked { self.running = max(0, self.running - 1) }
    }

    // MARK: Private

    private let lock = NSLock()
    private var requested = false
    private var running = 0

    private func locked<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}

// MARK: - Message + interrupted reply

extension Message {
    /// Metadata key marking a reply that was cut off when its turn
    /// stopped for the background (H3).
    ///
    /// The reply is saved so the chat still shows what had been written
    /// if the app is killed while away, but models never read it: the
    /// turn that finishes the reply writes it whole.
    public static let interruptedReplyKey = "aria.interruptedReply"

    /// Whether this is a reply cut off by a stop (H3).
    public var isInterruptedReply: Bool {
        self.metadata[Self.interruptedReplyKey] != nil
    }
}
