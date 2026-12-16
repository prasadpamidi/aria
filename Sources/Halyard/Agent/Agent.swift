import Foundation
import Logging
import Tracing

// MARK: - Agent

/// Halyard's tool-calling agent.
///
/// `Agent` orchestrates an `LLMProvider` and a set of `AnyTool`s in a
/// streaming control loop. Each invocation produces an isolated
/// `AgentState` — the agent itself holds no mutable state, so it is a
/// `Sendable` value and can be reused across calls and tasks freely.
///
/// Concurrency:
/// - All work runs inside a single `Task` per `stream` call.
/// - Cancelling the consumer's iteration cancels the underlying task.
/// - Tool execution honors `Task.isCancelled` and the per-tool timeout
///   from `AgentConfig`.
public struct Agent: Sendable {
    // MARK: Lifecycle

    public init(config: AgentConfig) {
        self.config = config
    }

    // MARK: Public

    /// Read access to the agent's static configuration. Public so
    /// out-of-module extensions (e.g., `HalyardApple`'s
    /// `respond(_:as:)`) can resolve the provider; the loop helpers in
    /// sibling files in this module also rely on it.
    public let config: AgentConfig

    /// Stream the agent's events for the given input.
    ///
    /// The returned stream emits `AgentEvent`s as they happen. The stream
    /// finishes when the agent reaches a terminal state (model ended its
    /// turn naturally, max steps reached, an error occurred, or the
    /// consumer cancelled).
    public func stream(
        _ input: AgentInput,
        options: RunOptions = RunOptions()
    ) -> AsyncThrowingStream<AgentEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await withSpan(HalyardSemConv.Span.agentRun, ofKind: .internal) { span in
                    span.attributes[HalyardSemConv.GenAI.system] =
                        self.config.provider.capabilities.modelIdentifier
                    span.attributes[HalyardSemConv.GenAI.requestModel] =
                        self.config.provider.capabilities.modelIdentifier
                    span.attributes[HalyardSemConv.GenAI.operationName] = "chat"
                    if let threadId = self.config.threadId {
                        span.attributes[HalyardSemConv.Halyard.threadId] = threadId
                    }
                    let scope = self.config.toolCallLedger == nil && self.config.toolGate == nil
                        && self.config.toolAudit == nil && self.config.guardrails == nil
                        ? nil
                        : ToolCallScope(
                            threadId: self.config.threadId ?? UUID().uuidString,
                            runId: UUID().uuidString,
                            ledger: self.config.toolCallLedger,
                            gate: self.config.toolGate,
                            audit: self.config.toolAudit,
                            guardrails: self.config.guardrails
                        )
                    let budget = await self.makeTurnBudget()
                    await ToolCallScope.$current.withValue(scope) {
                        await TurnBudget.$current.withValue(budget) {
                            await self.runLoopHandlingErrors(
                                input: input,
                                options: options,
                                continuation: continuation
                            )
                        }
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private static let logger = Logger(label: "com.halyard.agent")

    /// The turn's budget: the configured limits, as the device's
    /// conditions allow when the agent reads them (D2), read once a
    /// turn.
    private func makeTurnBudget() async -> TurnBudget {
        let conditions = await self.config.deviceConditions?.read()
        return TurnBudget(
            limits: conditions.map { self.config.deviceAdaptation.limits(self.config.turnLimits, under: $0) }
                ?? self.config.turnLimits,
            maxSteps: self.config.maxSteps,
            conditions: conditions
        )
    }

    private static func validateConfig(_ config: AgentConfig) throws {
        if !config.tools.isEmpty, !config.provider.capabilities.supportsToolUse {
            throw AgentError.configurationInvalid(
                "Provider \(config.provider.capabilities.modelIdentifier) does not support "
                    + "tool use, but \(config.tools.count) tool(s) were configured"
            )
        }
        if config.maxSteps <= 0 {
            throw AgentError.configurationInvalid("maxSteps must be > 0")
        }
    }

    /// Wraps `runLoop` in the agent's error envelope: surface a typed
    /// `AgentError`, finish the stream, and emit a final `.error` event
    /// so consumers see the same value as the throw.
    private func runLoopHandlingErrors(
        input: AgentInput,
        options: RunOptions,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async {
        do {
            try await self.runLoop(
                input: input,
                options: options,
                continuation: continuation
            )
        } catch is CancellationError {
            continuation.yield(.error(.cancelled))
            continuation.finish(throwing: AgentError.cancelled)
        } catch let error as AgentError {
            continuation.yield(.error(error))
            continuation.finish(throwing: error)
        } catch {
            let wrapped = AgentError.providerFailed(
                "Agent loop failed",
                underlying: ErrorBox(error)
            )
            continuation.yield(.error(wrapped))
            continuation.finish(throwing: wrapped)
        }
    }

    private func runLoop(
        input: AgentInput,
        options: RunOptions,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws {
        try Self.validateConfig(self.config)
        // Too hot to generate on device (D2): refuse before anything
        // runs or is saved, so the app can send the same message to a
        // cloud model.
        if let conditions = TurnBudget.current?.conditions, self.config.deviceAdaptation.refuses(conditions) {
            throw AgentError.providerRejected(ProviderFailure(
                kind: .providerUnavailable,
                message: DeviceAdaptation.refusalMessage
            ))
        }

        var state = self.makeInitialState(input: input, continuation: continuation)
        state = try await self.applyMiddleware(state) { middleware, current in
            try await middleware.beforeRun(current)
        }

        // The last step of a turn is always a wrap-up (D1), so the loop
        // ends on a terminal step at the latest on step `maxSteps`.
        for stepIndex in 0..<self.config.maxSteps {
            try options.checkpoint()
            // Asked to stop for the background (H3): before the next
            // model call, once the step before it is saved.
            try TurnStop.current?.checkpoint()
            let wrapUp = TurnBudget.current?.wrapUpReason(stepIndex: stepIndex)
            continuation.yield(.stepStart(stepIndex))
            let (newState, outcome) = try await self.runOneStep(
                stepIndex: stepIndex,
                state: state,
                wrapUp: wrapUp,
                continuation: continuation
            )
            state = newState
            HalyardMetrics.agentStepsTotal.increment()
            continuation.yield(.stepEnd(stepIndex))
            state.stepCount += 1

            if outcome.isTerminal {
                state.turnLimit = wrapUp
                // A turn stopped by its step ceiling still says so,
                // though it now ends with an answer.
                let reason: FinishReason =
                    if case .steps = wrapUp {
                        .maxStepsReached
                    } else {
                        outcome.finishReason
                    }
                try await self.finalize(state: &state, finishReason: reason, continuation: continuation)
                return
            }
        }

        try await self.finalize(
            state: &state,
            finishReason: .maxStepsReached,
            continuation: continuation
        )
    }

    /// Run one step inside a `agent.step` span: apply beforeStep, run
    /// the provider/tool round, apply afterStep. Returns the new state
    /// and the step's outcome.
    private func runOneStep(
        stepIndex: Int,
        state: AgentState,
        wrapUp: TurnLimitReason?,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> (AgentState, StepOutcome) {
        try await withSpan(HalyardSemConv.Span.agentStep, ofKind: .internal) { span in
            span.attributes[HalyardSemConv.Halyard.stepIndex] = stepIndex
            var localState = try await self.applyMiddleware(state) { mw, current in
                try await mw.beforeStep(current)
            }
            try TurnStop.current?.checkpoint()
            let outcome = try await self.runStep(
                state: localState,
                wrapUp: wrapUp,
                continuation: continuation
            )
            localState = outcome.state
            localState = try await self.applyMiddleware(localState) { mw, current in
                try await mw.afterStep(current)
            }
            // The step, its calls and their results are saved: its
            // calls are no longer open (G2).
            if let scope = ToolCallScope.current, let ledger = scope.ledger {
                try await ledger.close(threadId: scope.threadId, runId: scope.runId)
            }
            return (localState, outcome)
        }
    }

    /// Apply afterRun middleware and finish the stream with the
    /// terminal `AgentEvent.finish(reason)`. Mutates `state` so the
    /// caller can return early after invoking.
    private func finalize(
        state: inout AgentState,
        finishReason: FinishReason,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws {
        let finalEvent = AgentEvent.finish(finishReason)
        TurnBudget.current?.markAnswered()
        state = try await self.applyMiddleware(state) { mw, current in
            try await mw.afterRun(current, finalEvent: finalEvent)
        }
        // The run answered with earlier runs' interrupted calls in
        // view, so they stop guarding repeats.
        if let scope = ToolCallScope.current, let ledger = scope.ledger {
            try await ledger.close(threadId: scope.threadId, runId: nil)
        }
        state.lastFinishReason = finishReason
        continuation.yield(finalEvent)
        continuation.finish()
    }

    private func makeInitialState(
        input: AgentInput,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) -> AgentState {
        let threadId = ToolCallScope.current?.threadId ?? self.config.threadId ?? UUID().uuidString
        var messages: [Message] = []
        for message in input.messages {
            messages.append(message)
            continuation.yield(.userMessageReceived(message))
        }
        return AgentState(threadId: threadId, messages: messages)
    }

    private func applyMiddleware(
        _ state: AgentState,
        block: (any AgentMiddleware, AgentState) async throws -> AgentState
    ) async throws -> AgentState {
        var current = state
        for middleware in self.config.middleware {
            current = try await block(middleware, current)
        }
        return current
    }
}
