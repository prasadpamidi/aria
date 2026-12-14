import Foundation

// MARK: - FactExtractionMiddleware

/// Once per run, scans the user message that started the run for
/// durable facts and proposes each one to a `MemoryGate` for
/// persistence.
///
/// **Two-stage architecture.** This middleware owns *message-level
/// decomposition*: it asks an extractor LLM to turn one user
/// message into a list of candidate fact strings. It does **not**
/// own validation, dedup, or the write itself — those are the
/// `MemoryGate`'s job. Routing through a gate means this auto path
/// and the `RememberTool` proposal path share one policy: the
/// validator inside the gate decides what counts as a durable user
/// fact, the gate dedupes against existing memory, and the gate
/// stamps `source` metadata.
///
/// **When it runs.** `beforeRun` notes the run's newest user message
/// (the turn's input) in `AgentState.scratchpad`; `afterRun` extracts
/// from that message, once, however many steps the run took. Reading
/// the message noted at the start, rather than searching the list at
/// the end, matters because other middleware reshape the list: a
/// window can trim a long tool turn's input out of the prompt before
/// the run ends. A run that ends in an error never reaches `afterRun`,
/// so nothing is extracted from it.
///
/// An earlier version ran in `afterStep` and only fired when the last
/// message was the user's. The loop always appends the assistant's
/// reply before `afterStep`, so in a real run it never fired (F1 in
/// `docs/evals.md`).
///
/// **Cost.** One extractor call per run, plus one validator call
/// per candidate fact inside the gate. Both are typically cheap
/// (auxiliary LLMs); the gate's validator dominates the
/// pipeline-correctness end of things.
///
/// **Graceful degradation.** Extractor errors are swallowed; gate
/// rejections are not retried; gate write failures are swallowed.
/// The agent's reply has already been delivered — failing this
/// observational pass would be user-visible while gaining nothing.
///
/// **Ordering.** Position in the middleware chain doesn't matter;
/// can go last.
public struct FactExtractionMiddleware: AgentMiddleware {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - gate: Sole authority for memory writes. The middleware
    ///     proposes candidate facts; the gate validates, dedupes,
    ///     and persists.
    ///   - extractor: Async function the middleware calls with the
    ///     run's user message, returns a list of candidate fact
    ///     strings. An empty list means "nothing worth saving from
    ///     this turn." The extractor is *separate* from the gate's
    ///     validator — extractor does message decomposition, gate
    ///     does per-fact validation.
    ///   - extraMetadata: Caller-provided metadata merged into each
    ///     accepted memory (e.g. `["thread_id": …]` for audit, or the
    ///     source message's text for a provenance check). Receives the
    ///     final state and the message facts were extracted from;
    ///     read the message from the second argument, because the
    ///     state's list may no longer contain it. The gate adds
    ///     `source = "auto_extracted"` automatically.
    public init(
        gate: any MemoryGate,
        extractor: @escaping @Sendable (Message) async throws -> [String],
        extraMetadata: @escaping @Sendable (AgentState, Message) -> [String: JSONValue]
    ) {
        self.gate = gate
        self.extractor = extractor
        self.extraMetadata = extraMetadata
    }

    /// - Parameters:
    ///   - extraMetadata: Metadata from the final state alone. The
    ///     state's messages may no longer include the source message
    ///     (see the type's docs); use the two-argument form to read it.
    public init(
        gate: any MemoryGate,
        extractor: @escaping @Sendable (Message) async throws -> [String],
        extraMetadata: @escaping @Sendable (AgentState) -> [String: JSONValue] = { _ in [:] }
    ) {
        self.init(gate: gate, extractor: extractor, extraMetadata: { state, _ in extraMetadata(state) })
    }

    // MARK: Public

    /// Scratchpad key holding the run's user message until `afterRun`.
    public static let sourceMessageKey = "aria.factExtraction.sourceMessage"

    public func beforeRun(_ state: AgentState) async throws -> AgentState {
        // The input is appended after any history, so the newest user
        // message at the start of the run is the one this turn sent.
        guard let source = state.messages.last(where: { $0.role == .user }),
              let encoded = try? JSONValue.encode(source) else {
            return state
        }
        var newState = state
        newState.scratchpad[Self.sourceMessageKey] = encoded
        // Extraction and one check of what it finds run after the
        // answer: keep room for them in the turn's budget (D1).
        TurnBudget.current?.reserveHidden("extract")
        TurnBudget.current?.reserveHidden("validate")
        return newState
    }

    public func afterRun(_ state: AgentState, finalEvent _: AgentEvent) async throws -> AgentState {
        var newState = state
        guard let encoded = newState.scratchpad.removeValue(forKey: Self.sourceMessageKey),
              let source = try? encoded.decode(Message.self) else {
            return state
        }

        // A turn with no model call left (D1) skips extraction, as if
        // the extractor had failed.
        guard TurnBudget.current?.admitHidden("extract") ?? true else {
            return newState
        }
        let facts: [String]
        do {
            facts = try await self.extractor(source)
        } catch {
            // Fail-open at the extraction stage: extractor failure
            // shouldn't break the user-visible turn.
            return newState
        }

        guard !facts.isEmpty else {
            return newState
        }

        let metadata = self.extraMetadata(newState, source)
        for fact in facts {
            do {
                _ = try await self.gate.propose(
                    fact: fact,
                    source: .autoExtracted,
                    metadata: metadata
                )
            } catch {
                // Per-fact gate failures are logged at the gate
                // level; propose throws only for unrecoverable store
                // errors and even then we want to try the next fact.
                continue
            }
        }

        return newState
    }

    // MARK: Private

    private let gate: any MemoryGate
    private let extractor: @Sendable (Message) async throws -> [String]
    private let extraMetadata: @Sendable (AgentState, Message) -> [String: JSONValue]
}
