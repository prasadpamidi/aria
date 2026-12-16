import Foundation
import Halyard

// MARK: - CrashPlan

/// Simulates the app being killed at one point of a turn (G2).
///
/// On a phone a run ends mid-call far more often than on a desktop:
/// jetsam reclaims memory, the user swipes the app away, the system
/// suspends it. The stores, the model and the tools of an eval turn
/// call `tick` before every step that matters (a history write, a
/// ledger write, a model event, a tool's side effect). At the planned
/// point the "process dies": `tick` throws, and from then on every
/// write is dropped and no side effect happens, as if nothing after
/// that point ran. The next turn is the relaunch: a fresh agent over
/// the same stores.
///
/// Bound with `CrashPlan.$current` around a turn; the pieces read it
/// when they run, including inside tasks the turn starts.
public final class CrashPlan: @unchecked Sendable {
    // MARK: Lifecycle

    /// - Parameter crashAt: The point, counted from 1, where the
    ///   process dies; `nil` only counts points.
    public init(crashAt: Int?) {
        self.crashAt = crashAt
        self.backgroundAt = nil
        self.onBackground = nil
    }

    /// Sends the app to the background at point `backgroundAt` instead
    /// of killing it (H3): `onBackground` runs once there, before the
    /// step the point guards, and the turn goes on.
    public init(backgroundAt: Int, onBackground: @escaping @Sendable () -> Void) {
        self.crashAt = nil
        self.backgroundAt = backgroundAt
        self.onBackground = onBackground
    }

    // MARK: Public

    @TaskLocal public static var current: CrashPlan?

    public let crashAt: Int?

    public let backgroundAt: Int?

    /// Points reached, in order.
    public var points: [String] {
        self.locked { self.reached }
    }

    /// The point the process died at, if it did.
    public var crashedAt: String? {
        self.locked { self.crashLabel }
    }

    public var isCrashed: Bool {
        self.locked { self.crashLabel != nil }
    }

    /// Side effects that happened, by tool name.
    public var effects: [String] {
        self.locked { self.happened }
    }

    /// The point the app went to the background at, if it did (H3).
    public var backgroundedAt: String? {
        self.locked { self.backgroundLabel }
    }

    /// Mark a point; throws `SimulatedCrash` at the planned one and at
    /// every point after it. At a planned background point, runs the
    /// hook and goes on.
    public func tick(_ label: String) throws {
        let (crash, background): (Bool, Bool) = self.locked {
            if self.crashLabel != nil {
                return (true, false)
            }
            self.reached.append(label)
            if self.reached.count == self.crashAt {
                self.crashLabel = label
                return (true, false)
            }
            if self.reached.count == self.backgroundAt {
                self.backgroundLabel = label
                return (false, true)
            }
            return (false, false)
        }
        if background {
            self.onBackground?()
        }
        if crash {
            throw SimulatedCrash()
        }
    }

    /// Record a side effect, unless the process is already dead.
    @discardableResult
    public func recordEffect(_ name: String) -> Bool {
        self.locked {
            guard self.crashLabel == nil else {
                return false
            }
            self.happened.append(name)
            return true
        }
    }

    // MARK: Private

    private let lock = NSLock()
    private var reached: [String] = []
    private var happened: [String] = []
    private var crashLabel: String?
    private var backgroundLabel: String?
    private let onBackground: (@Sendable () -> Void)?

    private func locked<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}

// MARK: - SimulatedCrash

/// What `CrashPlan.tick` throws once the simulated process has died.
public struct SimulatedCrash: Error, CustomStringConvertible, Sendable {
    public var description: String {
        "simulated crash"
    }
}

// MARK: - CrashableChatHistory

/// A `ChatHistory` whose writes are crash points. Reads are not: a read
/// that never happened changes nothing on disk.
public struct CrashableChatHistory: ChatHistory {
    // MARK: Lifecycle

    public init(_ base: any ChatHistory) {
        self.base = base
    }

    // MARK: Public

    public func append(_ message: Message, threadId: String) async throws {
        try CrashPlan.current?.tick("history.save")
        try await self.base.append(message, threadId: threadId)
    }

    public func appendAll(_ messages: [Message], threadId: String) async throws {
        try CrashPlan.current?.tick("history.save")
        try await self.base.appendAll(messages, threadId: threadId)
    }

    public func messages(threadId: String, limit: Int?, before: Date?) async throws -> [Message] {
        try await self.base.messages(threadId: threadId, limit: limit, before: before)
    }

    public func clear(threadId: String) async throws {
        try CrashPlan.current?.tick("history.clear")
        try await self.base.clear(threadId: threadId)
    }

    public func threads() async throws -> [String] {
        try await self.base.threads()
    }

    // MARK: Private

    private let base: any ChatHistory
}

// MARK: - CrashableToolCallLedger

/// A `ToolCallLedger` whose writes are crash points.
public struct CrashableToolCallLedger: ToolCallLedger {
    // MARK: Lifecycle

    public init(_ base: any ToolCallLedger) {
        self.base = base
    }

    // MARK: Public

    public func write(_ record: ToolCallRecord) async throws {
        try CrashPlan.current?.tick("ledger.\(record.state.rawValue)")
        try await self.base.write(record)
    }

    public func open(threadId: String) async throws -> [ToolCallRecord] {
        try await self.base.open(threadId: threadId)
    }

    public func close(threadId: String, runId: String?) async throws {
        try CrashPlan.current?.tick("ledger.close")
        try await self.base.close(threadId: threadId, runId: runId)
    }

    // MARK: Private

    private let base: any ToolCallLedger
}

// MARK: - CrashableProvider

/// A provider whose every event is a crash point.
final class CrashableProvider: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: any LLMProvider) {
        self.base = base
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let inner = self.base.stream(messages: messages, tools: tools, options: options)
        guard let plan = CrashPlan.current else {
            return inner
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in inner {
                        try plan.tick("model.event")
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private let base: any LLMProvider
}
