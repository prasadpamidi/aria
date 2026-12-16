import Foundation

// MARK: - ToolResultAllowance

/// What the tool results of one model attempt may cost together, for
/// a provider that runs tools inside its own session.
///
/// `DefaultContextAssembler` fits a turn's results into the result
/// share together (S13c), but only for results it can see: the ones
/// already in history. A provider that runs tools itself, as
/// FoundationModels does, feeds each result back into generation
/// before the assembler sees it, so each one was bounded to the whole
/// share on its own and two large results in one turn cost two shares.
///
/// The allowance hands out what is left: the first result may use the
/// whole share, each later one what the results before it left, but
/// never less than `floor`, so a crowded turn still shows every
/// result's header and a way to read on. A result that fits its part
/// passes whole and is charged what it costs.
///
/// One allowance serves one attempt. Calls that overlap may each be
/// given the same remainder; the allowance is charged as each returns.
public final class ToolResultAllowance: @unchecked Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - policy: Bounds each result; its `maxTokens` is the share the
    ///     results split, and its store and counter are used for every
    ///     digest.
    ///   - floor: The fewest tokens a result is bounded to.
    public init(policy: ToolResultPolicy, floor: Int = DefaultContextAssembler.minimumResultShare) {
        self.policy = policy
        self.floor = max(1, floor)
        self.remaining = policy.maxTokens
    }

    // MARK: Public

    /// The tokens results have not used yet.
    public var tokensLeft: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.remaining
    }

    /// `text` bounded to what the allowance has left, and charged to it.
    public func bound(_ text: String, toolName: String, readerAvailable: Bool) async -> String {
        guard self.policy.maxTokens < .max else {
            return text
        }
        let limit = self.withLock { max(self.floor, self.remaining) }
        let part = ToolResultPolicy(
            maxTokens: min(self.policy.maxTokens, limit),
            store: self.policy.store,
            tokenCounter: self.policy.tokenCounter
        )
        let bounded = await part.bound(text, toolName: toolName, readerAvailable: readerAvailable)
        let cost = self.policy.tokenCounter.count(text: bounded)
        self.withLock { self.remaining = max(0, self.remaining - cost) }
        return bounded
    }

    // MARK: Private

    private let policy: ToolResultPolicy
    private let floor: Int
    private let lock = NSLock()
    private var remaining: Int

    private func withLock<T>(_ body: () -> T) -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        return body()
    }
}
