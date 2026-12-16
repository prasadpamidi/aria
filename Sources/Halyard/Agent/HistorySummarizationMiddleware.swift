import Foundation

// MARK: - HistorySummarizationMiddleware

/// Compresses the older portion of conversation history into a single
/// summary system message when the message count exceeds a trigger
/// threshold, preserving the most recent turns verbatim.
///
/// **What this is for.** `HistoryWindowMiddleware` drops oldest turns
/// to fit a budget — works for thread-bounded sessions, loses gist for
/// long-running threads. Summarization preserves the *meaning* of
/// older turns by collapsing them into one cheap-to-carry system
/// message: "user is vegetarian, prefers strength training mornings,
/// has a knee injury…" The thread can grow indefinitely; tokens stay
/// bounded; the model still "remembers" what mattered.
///
/// **What it preserves.** All pre-existing system messages stay above
/// the summary (instructions + RAG recall don't get summarized).
/// At least the most recent `keepRecentTurns` non-system messages
/// survive verbatim (recent turns are usually the most
/// context-sensitive), widened back to the start of their turn so the
/// summary never splits a question from its answer or a tool call
/// from its result.
/// The summary itself becomes a new `.system` message inserted between
/// the original systems and the kept-recent tail.
///
/// **Cost.** `HistoryMiddleware` never saves the summary (it saves
/// conversation, not injected context), so every turn loads the whole
/// history again and the trigger stays met for the rest of the thread.
/// Summarizing the whole older slice on each of those turns is one
/// hidden model call per turn over an ever longer input. Instead the
/// summary is kept in a `HistorySummaryCache`, with how much of the
/// thread it covers, and on later turns:
///
/// - **Reused** while fewer than `extendAfterMessages` messages have
///   left the recent tail since it was made. Those messages are sent
///   verbatim between the summary and the tail, so nothing is lost.
/// - **Extended** once that many have built up: the summarizer gets the
///   previous summary message followed by only the new messages, never
///   the whole thread again.
/// - **Rebuilt** from the whole older slice only when the history no
///   longer starts with what the summary covered (an edited or
///   different thread).
///
/// Apps that build a new middleware for every send (Avyra rebuilds
/// its agent per message) must pass the same `cache` to each one, or
/// every turn starts from an empty cache and rebuilds.
///
/// **Graceful degradation.** If the summarizer throws, the middleware
/// leaves state untouched and the turn proceeds with the full
/// untrimmed history. Losing a turn over a summarizer outage is worse
/// than a slow turn with a long prompt — fail-open is the right
/// default here.
///
/// **Ordering.** Pair with `HistoryMiddleware` (loads from store) and
/// `HistoryWindowMiddleware` (hard cap). Typical chain:
///   1. `HistoryMiddleware` — load persisted history
///   2. `HistorySummarizationMiddleware` — compress older portion
///   3. `HistoryWindowMiddleware` — hard cap belt-and-braces
///   4. `RAGMiddleware` — prepend recalled facts
public struct HistorySummarizationMiddleware: AgentMiddleware {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - triggerAfterTurns: When the count of non-system messages
    ///     exceeds this number, the middleware fires. Equality is the
    ///     boundary; strict-greater-than triggers.
    ///   - keepRecentTurns: How many of the most recent non-system
    ///     messages to keep verbatim (not summarized), at least. The
    ///     kept part starts at the user message of the turn this count
    ///     lands in, so it can be longer. Anything older gets
    ///     compressed.
    ///   - triggerAfterCharacters: Fires when the non-system history
    ///     exceeds this many characters, regardless of message count.
    ///     `nil` disables the size trigger.
    ///
    ///     Counting messages alone measures the wrong thing. A thinking
    ///     model puts hundreds of tokens of working-out into a single
    ///     assistant turn, so six "recent" messages can fill most of a
    ///     4,096-token window while sitting comfortably under any turn
    ///     threshold — observed as 94% utilisation after five short
    ///     exchanges, with compaction never firing.
    ///
    ///     Characters rather than tokens because this layer has no
    ///     `TokenCounter`; the trigger only needs to be roughly right,
    ///     and the assembler enforces the real budget downstream.
    ///   - extendAfterMessages: How many messages may pile up between
    ///     the summary and the recent tail, sent verbatim, before the
    ///     summary is extended to cover them. `nil` means
    ///     `triggerAfterTurns - keepRecentTurns + 1`: extend once the
    ///     verbatim part would pass the same count that triggered the
    ///     first summary, so the prompt stays within what you
    ///     configured. Lower means more summarizer calls and a
    ///     shorter prompt between them.
    ///   - cache: Where summaries live between steps and turns. Pass
    ///     one instance to every middleware built for the same
    ///     conversation; the default is private to this middleware.
    ///   - summarizer: Async function the middleware calls with the
    ///     messages to summarize, returns the summary text that becomes
    ///     the new `.system` message. On a first summary it gets the
    ///     older non-system slice. When extending, the first message is
    ///     the previous summary (a `.system` message starting with
    ///     `summaryPrefix`) and the rest are the messages it doesn't
    ///     cover yet. Errors are swallowed (fail-open, see above).
    public init(
        triggerAfterTurns: Int,
        keepRecentTurns: Int,
        triggerAfterCharacters: Int? = 6000,
        extendAfterMessages: Int? = nil,
        cache: HistorySummaryCache = HistorySummaryCache(),
        summarizer: @escaping @Sendable ([Message]) async throws -> String
    ) {
        self.triggerAfterTurns = triggerAfterTurns
        self.keepRecentTurns = keepRecentTurns
        self.triggerAfterCharacters = triggerAfterCharacters
        self.extendAfterMessages = max(1, extendAfterMessages ?? triggerAfterTurns - keepRecentTurns + 1)
        self.summarizer = summarizer
        self.cache = cache
    }

    // MARK: Public

    /// First line of every summary message this middleware writes.
    ///
    /// Framed as background: on device (E1), a summary that said "the
    /// user prefers weather-related inquiries" under a bare heading made
    /// the small model refuse anything that wasn't weather ("I can't
    /// provide information outside of weather-related inquiries").
    public static let summaryPrefix =
        "Earlier conversation summary (background only; it doesn't limit what you can help with now):"

    public func beforeStep(_ state: AgentState) async throws -> AgentState {
        // Partition into systems (always preserved) and the rest.
        var systems: [Message] = []
        var nonSystem: [Message] = []
        for message in state.messages {
            if message.role == .system {
                systems.append(message)
            } else {
                nonSystem.append(message)
            }
        }

        // A later step of the same run carries the summary this
        // middleware put in on an earlier step. Then the list already
        // starts after what it covers.
        let cached = self.cache.entry(threadId: state.threadId)
        var resumed = false
        if let cached, let index = systems.firstIndex(of: cached.summary) {
            systems.remove(at: index)
            resumed = true
        }

        // Trigger gate: strictly more non-system messages than the
        // threshold, AND there's an actual older slice to summarize
        // after carving out `keepRecentTurns`.
        // Either trigger fires: too many turns, or too much text. The
        // second exists because the first cannot see size, and size is
        // what actually overflows a window.
        let characters = nonSystem.reduce(0) { $0 + $1.textContent.count }
        let overCount = nonSystem.count > self.triggerAfterTurns
        let overSize = self.triggerAfterCharacters.map { characters > $0 } ?? false
        // Keep at least `keepRecentTurns` messages, from the start of
        // the turn the count lands in: a cut mid-turn can keep a tool
        // result without its call, which FoundationModels refuses
        // ("Unable to tokenize prompt"), and opens the request with a
        // reply. Nothing to summarize if that turn is the first.
        let pivot = ConversationTurns.turnStart(
            atOrBefore: nonSystem.count - self.keepRecentTurns,
            in: nonSystem
        )
        guard overCount || overSize, pivot > 0 else {
            return state
        }
        let keys = nonSystem.map(Self.key)

        let older = Array(nonSystem.prefix(pivot))
        let recent = Array(nonSystem.suffix(from: pivot))

        func compacted(_ summary: Message, verbatim: ArraySlice<Message> = []) -> AgentState {
            var newState = state
            newState.messages = systems + [summary] + verbatim + recent
            return newState
        }

        // Reuse or extend the summary of this thread when the older
        // slice is what it covered plus newer messages.
        if let entry = cached, let covered = Self.coveredPrefix(of: keys, by: entry, resumed: resumed) {
            let uncovered = older.dropFirst(covered)
            if uncovered.count < self.extendAfterMessages {
                return compacted(entry.summary, verbatim: uncovered)
            }
            // Fail-open: keep the summary we have and send the rest
            // verbatim, which is still shorter than the full history.
            guard TurnBudget.current?.admitHidden("summarize") ?? true,
                  let text = try? await self.summarizer([entry.summary] + uncovered) else {
                return compacted(entry.summary, verbatim: uncovered)
            }
            let coveredKeys = entry.coveredKeys + keys[covered..<pivot]
            return compacted(self.store(text, coveredKeys: coveredKeys, threadId: state.threadId))
        }

        // First summary of this thread, or the history changed under it.
        // Fail-open: any error leaves state untouched.
        guard TurnBudget.current?.admitHidden("summarize") ?? true,
              let text = try? await self.summarizer(older) else {
            return state
        }
        return compacted(self.store(text, coveredKeys: Array(keys[..<pivot]), threadId: state.threadId))
    }

    // MARK: Internal

    /// Identifies a message by role and text, so a later history that
    /// starts with the messages a summary covered can reuse it. Roles
    /// are included so a user/assistant swap invalidates the cache.
    ///
    /// FNV-1a over the UTF-8 bytes, not `Hasher`: `Hasher` is seeded per
    /// process, and a summary kept across a relaunch (R6c) must still
    /// match the messages it covered.
    static func key(_ message: Message) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in Array(message.role.rawValue.utf8) + [0x1F] + Array(message.textContent.utf8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    // MARK: Private

    private let triggerAfterTurns: Int
    private let keepRecentTurns: Int
    private let triggerAfterCharacters: Int?
    private let extendAfterMessages: Int
    private let summarizer: @Sendable ([Message]) async throws -> String
    private let cache: HistorySummaryCache

    /// How many leading messages of `keys` the summary already covers,
    /// or `nil` if the list doesn't continue from it.
    private static func coveredPrefix(
        of keys: [UInt64],
        by entry: HistorySummaryCache.Entry,
        resumed: Bool
    ) -> Int? {
        if resumed {
            // The covered messages were replaced by the summary itself.
            return 0
        }
        let count = entry.coveredKeys.count
        guard count <= keys.count, keys.prefix(count).elementsEqual(entry.coveredKeys) else {
            return nil
        }
        return count
    }

    private func store(_ text: String, coveredKeys: [UInt64], threadId: String) -> Message {
        let summary = Message.system("\(Self.summaryPrefix)\n\(text)")
        self.cache.put(threadId: threadId, HistorySummaryCache.Entry(summary: summary, coveredKeys: coveredKeys))
        return summary
    }
}

// MARK: - HistorySummaryCache

/// The summary of each thread and how much of the thread it covers,
/// shared by every `HistorySummarizationMiddleware` given the same
/// instance.
///
/// Hold one for as long as the conversation lives (an app-scoped
/// object) and pass it to each middleware you build for it. One entry
/// per thread: a newer summary replaces the older one.
///
/// In memory only by default; after a relaunch the first turn over the
/// trigger summarized the whole thread again (R6c). Give it a
/// `HistorySummaryStore` (such as `FileHistorySummaryStore`) and each
/// summary is saved as it is written and read back the first time a
/// thread asks after a relaunch. The store is not the conversation: the
/// history still holds every message, and a summary that no longer
/// matches the history's first messages is not used.
///
/// `@unchecked Sendable` because the lock guarantees serialized
/// access; Swift 6's checker can't infer that from `NSLock`.
public final class HistorySummaryCache: @unchecked Sendable {
    // MARK: Lifecycle

    /// - Parameter store: Where summaries outlive the process. `nil`
    ///   keeps them in memory.
    public init(store: (any HistorySummaryStore)? = nil) {
        self.store = store
    }

    // MARK: Public

    /// A thread's summary as a store keeps it.
    public struct Entry: Sendable, Codable, Equatable {
        // MARK: Lifecycle

        public init(summary: Message, coveredKeys: [UInt64]) {
            self.summary = summary
            self.coveredKeys = coveredKeys
        }

        // MARK: Public

        public let summary: Message
        /// One key per leading non-system message of the thread that
        /// the summary covers, to check a later history still starts
        /// with them.
        public let coveredKeys: [UInt64]
    }

    // MARK: Internal

    func entry(threadId: String) -> Entry? {
        self.lock.lock()
        if let entry = self.entries[threadId] {
            self.lock.unlock()
            return entry
        }
        self.lock.unlock()
        // A store that can't be read is a cache miss: the thread is
        // summarized again, as without a store.
        guard let loaded = try? self.store?.load(threadId: threadId) else {
            return nil
        }
        self.lock.lock()
        defer { self.lock.unlock() }
        self.entries[threadId] = self.entries[threadId] ?? loaded
        return self.entries[threadId]
    }

    func put(threadId: String, _ entry: Entry) {
        self.lock.lock()
        self.entries[threadId] = entry
        self.lock.unlock()
        try? self.store?.save(entry, threadId: threadId)
    }

    // MARK: Private

    private let store: (any HistorySummaryStore)?
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
}

// MARK: - HistorySummaryStore

/// Where `HistorySummaryCache` keeps summaries across launches (R6c).
public protocol HistorySummaryStore: Sendable {
    func load(threadId: String) throws -> HistorySummaryCache.Entry?
    func save(_ entry: HistorySummaryCache.Entry, threadId: String) throws
}

// MARK: - FileHistorySummaryStore

/// One JSON file per thread in `directory`, written atomically.
public struct FileHistorySummaryStore: HistorySummaryStore {
    // MARK: Lifecycle

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: Public

    public let directory: URL

    public func load(threadId: String) throws -> HistorySummaryCache.Entry? {
        let url = self.url(threadId)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try JSONDecoder().decode(HistorySummaryCache.Entry.self, from: Data(contentsOf: url))
    }

    public func save(_ entry: HistorySummaryCache.Entry, threadId: String) throws {
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: self.url(threadId), options: .atomic)
    }

    // MARK: Private

    /// The thread id hex-encoded, so any id is a safe file name.
    private func url(_ threadId: String) -> URL {
        let name = threadId.utf8.map { String(format: "%02x", $0) }.joined()
        return self.directory.appendingPathComponent("summary-\(name).json")
    }
}
