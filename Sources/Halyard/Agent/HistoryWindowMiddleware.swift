import Foundation

// MARK: - HistoryWindowMiddleware

/// Caps the message history passed to the provider on every step,
/// dropping the oldest whole turns until both a message-count limit
/// and a token-budget limit are satisfied.
///
/// **What this is for.** Persistent `ChatHistory` (loaded by
/// `HistoryMiddleware` on `beforeRun`) grows unbounded over the
/// lifetime of a thread. Without a cap, every turn re-sends the entire
/// transcript to the provider — eventually overflowing the model's
/// context window, burning tokens, and slowing first-token latency.
/// This middleware runs in `beforeStep` (after `HistoryMiddleware` has
/// loaded the history) and *windows* the state's messages down to a
/// bounded slice before the provider sees them.
///
/// **What it preserves.** System messages always survive — they carry
/// the agent's instructions and dropping them would change the model's
/// behavior. History goes a whole turn at a time (a user message and
/// everything up to the next one), so a tool result never stays
/// without the call that produced it and the window never opens with
/// a reply. That used to happen when the edge fell mid-turn, and
/// FoundationModels refuses such a request ("Unable to tokenize
/// prompt"). The newest turn always survives. While it is in progress
/// the message cap leaves it whole (S12c); over the token cap its
/// oldest results become notes that keep the call and a digest's saved
/// reference, and only if those still don't fit do whole
/// call-and-result pieces between its question and its last step go.
///
/// **What it does not do.** No I/O. No persistence side-effects.
/// `HistoryMiddleware` keeps writing every turn to storage (so future
/// runs can re-load the full transcript); this middleware only shapes
/// what gets sent on the wire *this* step. Pair with
/// `HistoryRetentionPolicy` to also bound the disk side.
///
/// **Token counting.** Default is a deliberately conservative
/// 4-chars-per-token heuristic — good enough to keep most prompts
/// under the budget without pulling in a vendor-specific tokenizer.
/// Callers who want exact counts can inject `tokenCounter` (e.g.
/// wrapping tiktoken). The middleware never calls a network; the
/// counter is purely local.
///
/// **Ordering.** Wire this *after* `HistoryMiddleware` (so the loaded
/// history is in `state.messages` when this middleware runs) and
/// *before* `RAGMiddleware` (so recalled facts don't get budgeted out
/// — they're typically prepended as a fresh system message, which is
/// preserved).
public struct HistoryWindowMiddleware: AgentMiddleware {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - maxTurns: Maximum number of non-system messages to keep.
    ///     Counts user/assistant/tool messages; system messages are
    ///     always preserved on top. Whole turns drop, so fewer may be
    ///     kept; the steps of the turn in progress are not counted, so
    ///     more may be. `nil` disables the cap.
    ///   - maxTokens: Maximum total token budget across ALL messages
    ///     (system + history). When exceeded, the oldest whole turns
    ///     drop until the budget fits. `nil` disables the token cap.
    ///   - tokenCounter: Optional per-message token counter. Defaults
    ///     to `max(1, message.textContent.count / 4)` — a rough
    ///     average across English text and code. Inject a real
    ///     tokenizer when you need exact accounting.
    ///
    /// At least one of `maxTurns` or `maxTokens` should be non-nil;
    /// otherwise the middleware is a no-op.
    public init(
        maxTurns: Int? = nil,
        maxTokens: Int? = nil,
        tokenCounter: (@Sendable (Message) -> Int)? = nil
    ) {
        self.maxTurns = maxTurns
        self.maxTokens = maxTokens
        self.tokenCounter = tokenCounter ?? Self.defaultTokenCounter
    }

    // MARK: Public

    public func beforeStep(_ state: AgentState) async throws -> AgentState {
        let windowed = Self.window(
            messages: state.messages,
            maxTurns: self.maxTurns,
            maxTokens: self.maxTokens,
            tokenCounter: self.tokenCounter
        )
        if windowed.count == state.messages.count {
            return state
        }
        var newState = state
        newState.messages = windowed
        return newState
    }

    // MARK: Internal

    /// Pure trimming logic — extracted so unit tests can drive it
    /// without standing up an Agent.
    static func window(
        messages: [Message],
        maxTurns: Int?,
        maxTokens: Int?,
        tokenCounter: (Message) -> Int
    ) -> [Message] {
        guard maxTurns != nil || maxTokens != nil else {
            return messages
        }
        // Whole turns, oldest first, so a tool call never leaves
        // without its result and the window never opens mid-turn.
        // System messages are kept and cost against the token cap.
        return ConversationTurns.trim(messages, cost: tokenCounter) { count, tokens in
            count <= (maxTurns ?? .max) && tokens <= (maxTokens ?? .max)
        }.messages
    }

    // MARK: Private

    /// 4-chars-per-token rough heuristic. Good enough for budgeting;
    /// callers needing exact counts inject a vendor tokenizer.
    private static let defaultTokenCounter: @Sendable (Message) -> Int = { message in
        max(1, message.textContent.count / 4)
    }

    private let maxTurns: Int?
    private let maxTokens: Int?
    private let tokenCounter: @Sendable (Message) -> Int
}
