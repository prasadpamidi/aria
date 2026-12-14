import Foundation

// MARK: - Session

/// One conversation, held for as long as the app talks in it (H1).
///
/// An app used to build an agent for every send and pass it whatever it
/// remembered to keep: the summary cache, the ledger, the grants. A
/// session keeps those `SessionParts` itself, builds each turn's agent
/// from them with its `SessionBlueprint`, and runs one turn at a time,
/// so two quick sends can't interleave their history.
///
/// Each turn the session reads the device's conditions once and, with a
/// `ModelRouter`, routes the turn by those conditions and the whole
/// conversation's size (A3), so routing no longer has to be rebuilt by
/// the app around every send.
///
/// `state()` says what the conversation is waiting on: a running turn,
/// approval cards (G4), calls an earlier run left open (G2).
/// `resume()` writes those open calls back without sending anything.
public actor Session {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - parts: The conversation's long-lived parts.
    ///   - provider: The model each turn runs on when there is no router.
    ///   - tools: The tools offered until `setTools(_:)` changes them.
    ///   - deviceConditions: Read once at the start of each turn.
    ///   - router: Picks each turn's model (A3). Build it with
    ///     `parts.cooldown` so a tier out of quota stays passed over.
    ///   - blueprint: Builds each turn's agent.
    public init(
        parts: SessionParts,
        provider: any LLMProvider,
        tools: [AnyTool] = [],
        deviceConditions: (any DeviceConditionsReading)? = nil,
        router: ModelRouter? = nil,
        blueprint: SessionBlueprint
    ) {
        self.parts = parts
        self.provider = provider
        self.tools = tools
        self.deviceConditions = deviceConditions
        self.router = router
        self.blueprint = blueprint
    }

    // MARK: Public

    public nonisolated let parts: SessionParts

    public nonisolated var threadId: String {
        self.parts.threadId
    }

    /// A reference that finds this session again through a `Harness`.
    public nonisolated var reference: SessionReference {
        SessionReference(threadId: self.parts.threadId)
    }

    /// Send `message` and stream the turn's events.
    ///
    /// A send made while a turn runs waits for it, then runs. Ending the
    /// stream early cancels the turn, or the wait for it.
    public nonisolated func send(_ message: Message) -> AsyncThrowingStream<AgentEvent, any Error> {
        self.send(.message(message))
    }

    /// Send `input` and stream the turn's events. See `send(_:)`.
    public nonisolated func send(_ input: AgentInput) -> AsyncThrowingStream<AgentEvent, any Error> {
        self.send(input, using: nil)
    }

    /// Send `input` with a blueprint of its own for this turn: a run that
    /// needs things only it has (its run record, an approval mailbox, a
    /// different agent definition), on the same thread, parts and queue
    /// as every other turn.
    public nonisolated func send(
        _ input: AgentInput,
        using blueprint: SessionBlueprint?
    ) -> AsyncThrowingStream<AgentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let starter = Task {
                let run = await self.enqueue(input, blueprint: blueprint, continuation: continuation)
                await withTaskCancellationHandler {
                    await run.value
                } onCancel: {
                    run.cancel()
                }
            }
            continuation.onTermination = { _ in starter.cancel() }
        }
    }

    /// The tools offered from the next turn on (an MCP server added,
    /// a skill turned on).
    public func setTools(_ tools: [AnyTool]) {
        self.tools = tools
    }

    /// The model from the next turn on, when there is no router.
    public func setProvider(_ provider: any LLMProvider) {
        self.provider = provider
    }

    /// The agent the next turn would run, without running it.
    public func nextTurnAgent() async -> Agent {
        let turn = await self.makeTurn(systemPrompt: self.blueprint.systemPrompt)
        return await Agent(config: self.blueprint.configure(turn))
    }

    /// What the conversation is waiting on.
    public func state() async -> SessionState {
        let pending = await self.parts.approvals?.pending
            .filter { $0.request.threadId == self.parts.threadId } ?? []
        let open = await (try? self.parts.toolCallLedger?.open(threadId: self.parts.threadId)) ?? []
        return SessionState(
            threadId: self.parts.threadId,
            isRunning: self.running > 0,
            queuedSends: max(0, self.running - 1),
            turnsSent: self.turnsSent,
            pendingApprovals: pending,
            interruptedCalls: open.filter { !$0.repaired },
            lastRoute: self.lastRoute?.tier,
            lastConditions: self.lastConditions
        )
    }

    /// Write calls an earlier run left open into the conversation now,
    /// rather than at the next send (G2): after a relaunch, so the chat
    /// shows what was running when the app was killed.
    ///
    /// Does nothing while a turn runs or with no ledger.
    /// - Returns: How many open calls there were.
    @discardableResult
    public func resume() async throws -> Int {
        guard self.running == 0, let ledger = self.parts.toolCallLedger else {
            return 0
        }
        let open = try await ledger.open(threadId: self.parts.threadId).filter { !$0.repaired }
        try await HistoryMiddleware.restoreInterruptedCalls(
            from: ledger,
            into: self.parts.history,
            threadId: self.parts.threadId
        )
        return open.count
    }

    // MARK: Private

    private let deviceConditions: (any DeviceConditionsReading)?
    private let router: ModelRouter?
    private let blueprint: SessionBlueprint
    private var provider: any LLMProvider
    private var tools: [AnyTool]
    private var tail: Task<Void, Never>?
    private var running = 0
    private var turnsSent = 0
    private var lastRoute: ModelRoute?
    private var lastConditions: DeviceConditions?

    /// Queue the turn behind the one before it. Runs on the actor, so the
    /// order of calls is the order of turns.
    private func enqueue(
        _ input: AgentInput,
        blueprint: SessionBlueprint?,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) -> Task<Void, Never> {
        let previous = self.tail
        self.running += 1
        let run = Task {
            await previous?.value
            await self.run(input, blueprint: blueprint ?? self.blueprint, continuation: continuation)
            self.running -= 1
        }
        self.tail = run
        return run
    }

    private func run(
        _ input: AgentInput,
        blueprint: SessionBlueprint,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async {
        guard !Task.isCancelled else {
            continuation.finish(throwing: CancellationError())
            return
        }
        let turn = await self.makeTurn(input: input, systemPrompt: blueprint.systemPrompt)
        self.turnsSent += 1
        let config = await blueprint.configure(turn)
        guard config.threadId == self.parts.threadId else {
            let error = AgentError.configurationInvalid(
                "A session's turn must run on its thread \(self.parts.threadId), not \(config.threadId ?? "nil")"
            )
            continuation.yield(.error(error))
            continuation.finish(throwing: error)
            return
        }
        do {
            for try await event in Agent(config: config).stream(input) {
                continuation.yield(event)
            }
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }

    /// Read the conditions once and route the turn.
    private func makeTurn(input: AgentInput? = nil, systemPrompt: String?) async -> SessionTurn {
        let conditions = await self.deviceConditions?.read()
        var route: ModelRoute?
        if let router = self.router {
            let earlier = await (try? self.parts.history.messages(threadId: self.parts.threadId)) ?? []
            let prompt = systemPrompt.map { [Message.system($0)] } ?? []
            let tokens = router.promptTokens(
                prompt + earlier + (input?.messages ?? []),
                tools: self.tools.map(\.definition)
            )
            route = router.route(conditions: conditions ?? .normal, promptTokens: tokens)
        }
        self.lastRoute = route
        self.lastConditions = conditions
        return SessionTurn(
            parts: self.parts,
            index: self.turnsSent,
            provider: route?.provider ?? self.provider,
            tools: self.tools,
            conditions: conditions,
            route: route
        )
    }
}

// MARK: - SessionState

/// What a session is doing and waiting on, for the app's UI and for
/// deciding whether it may suspend.
public struct SessionState: Sendable {
    public let threadId: String
    /// A turn is running or queued.
    public let isRunning: Bool
    /// Sends waiting behind the running turn.
    public let queuedSends: Int
    /// Turns this session has started.
    public let turnsSent: Int
    /// Approval cards open on this thread (G4).
    public let pendingApprovals: [PendingToolApproval]
    /// Calls an earlier run left open that `resume()` or the next send
    /// will write back (G2).
    public let interruptedCalls: [ToolCallRecord]
    /// Where the router sent the last turn.
    public let lastRoute: ModelTier?
    /// The conditions the last turn ran under.
    public let lastConditions: DeviceConditions?
}
