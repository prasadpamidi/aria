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
///
/// `suspend(grace:toolWait:)` and `wake()` take the session through the
/// app going to the background and back (H3).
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
        self.send(input, using: blueprint, finishingCutTurn: false)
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
        return await SessionState(
            threadId: self.parts.threadId,
            isRunning: self.running > 0,
            queuedSends: max(0, self.running - 1),
            turnsSent: self.turnsSent,
            pendingApprovals: pending,
            interruptedCalls: open.filter { !$0.repaired },
            lastRoute: self.lastRoute?.tier,
            lastConditions: self.lastConditions,
            isSuspended: self.stop.isRequested,
            hasCutTurn: self.phase == .parked,
            awaitsReply: self.running == 0 ? self.awaitsReply() : false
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

    // MARK: Internal

    var running = 0
    // Backgrounding (H3); see Session+Background.swift.

    /// Stops the running turn at a safe point and holds new ones.
    nonisolated let stop = TurnStop()
    var phase = TurnPhase.idle
    var consuming: Task<TurnEnding, Never>?
    var parked: CheckedContinuation<Bool, Never>?
    var held: [UUID: CheckedContinuation<Void, Never>] = [:]
    var keptCutReply = false
    var stoppedMidTool = false
    var finishesCutTurn = true

    /// Queue the turn behind the one before it. Runs on the actor, so the
    /// order of calls is the order of turns.
    func enqueue(
        _ input: AgentInput,
        blueprint: SessionBlueprint?,
        finishingCutTurn: Bool,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) -> Task<Void, Never> {
        let previous = self.tail
        self.running += 1
        let run = Task {
            await previous?.value
            await self.run(
                input,
                blueprint: blueprint ?? self.blueprint,
                finishingCutTurn: finishingCutTurn,
                continuation: continuation
            )
            self.running -= 1
        }
        self.tail = run
        return run
    }

    // MARK: Private

    private let deviceConditions: (any DeviceConditionsReading)?
    private let router: ModelRouter?
    private let blueprint: SessionBlueprint
    private var provider: any LLMProvider
    private var tools: [AnyTool]
    private var tail: Task<Void, Never>?
    private var turnsSent = 0
    private var lastRoute: ModelRoute?
    private var lastConditions: DeviceConditions?

    /// Run one turn; a turn stopped for the background waits for
    /// `wake()` and then finishes (H3).
    private func run(
        _ input: AgentInput,
        blueprint: SessionBlueprint,
        finishingCutTurn: Bool,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async {
        // A send made while suspended waits for `wake()`.
        await self.waitWhileSuspended()
        guard !Task.isCancelled else {
            continuation.finish(throwing: CancellationError())
            return
        }
        if finishingCutTurn, await !self.awaitsReply() {
            continuation.finish()
            return
        }
        var input = input
        var first = true
        while true {
            let ending = await self.runAgent(input, blueprint: blueprint, counts: first, continuation: continuation)
            first = false
            switch ending {
            case .finished:
                continuation.finish()
                return
            case let .failed(error):
                continuation.finish(throwing: error)
                return
            case .cut:
                guard await self.park(), !Task.isCancelled else {
                    continuation.yield(.error(.cancelled))
                    continuation.finish(throwing: AgentError.cancelled)
                    return
                }
                // Finish the turn: the thread holds its question, its
                // saved steps and its calls; nothing new is said.
                input = .messages([])
            }
        }
    }

    /// Run the turn's agent and forward its events. Ends `.cut` when the
    /// session's stop ended it.
    private func runAgent(
        _ input: AgentInput,
        blueprint: SessionBlueprint,
        counts: Bool,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async -> TurnEnding {
        let turn = await self.makeTurn(input: input, systemPrompt: blueprint.systemPrompt)
        if counts {
            self.turnsSent += 1
        }
        let config = await blueprint.configure(turn)
        guard config.threadId == self.parts.threadId else {
            let error = AgentError.configurationInvalid(
                "A session's turn must run on its thread \(self.parts.threadId), not \(config.threadId ?? "nil")"
            )
            continuation.yield(.error(error))
            return .failed(error)
        }
        let stop = self.stop
        let events = TurnStop.$current.withValue(stop) {
            Agent(config: config).stream(input)
        }
        let consume = Task<TurnEnding, Never> {
            var partial = ""
            do {
                for try await event in events {
                    partial = Self.cutReply(partial, after: event)
                    if stop.isRequested, case .error(.cancelled) = event {
                        continue
                    }
                    continuation.yield(event)
                }
                // Cancelled from `suspend` past its tool wait: the loop
                // ends without an error.
                return Task.isCancelled && stop.isRequested ? .cut(partial) : .finished
            } catch {
                return stop.isRequested && Self.isCancellation(error) ? .cut(partial) : .failed(error)
            }
        }
        self.phase = .running
        self.consuming = consume
        let ending = await withTaskCancellationHandler {
            await consume.value
        } onCancel: {
            consume.cancel()
        }
        self.consuming = nil
        if case let .cut(partial) = ending {
            await self.keepCutReply(partial)
            self.phase = .parked
        } else {
            self.phase = .idle
        }
        return ending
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
    /// Stopped for the background: sends wait for `wake()` (H3).
    public let isSuspended: Bool
    /// A turn stopped before it answered and waits for `wake()` (H3).
    public let hasCutTurn: Bool
    /// No turn runs and the thread's last question has no answer, as
    /// after a relaunch that followed a stop or a kill:
    /// `finishCutTurn()` answers it (H3).
    public let awaitsReply: Bool
}
