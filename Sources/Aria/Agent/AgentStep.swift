import Foundation

// MARK: - StepOutcome

extension Agent {
    /// What a single step produced. Threaded back to `runLoop` to drive
    /// the outer iteration.
    struct StepOutcome {
        let state: AgentState
        let finishReason: FinishReason
        /// `true` if this step ended the run (no tool calls or model
        /// signalled it was done).
        let isTerminal: Bool
    }

    /// Run one step of the agent loop: assemble messages, call the
    /// provider, accumulate tool calls, execute tools the agent owns,
    /// and record any tools the provider already executed.
    func runStep(
        state: AgentState,
        wrapUp: TurnLimitReason? = nil,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> StepOutcome {
        var workingState = state
        let fit = self.config.tokenCalibration?.fit
        let assembled = await self.assembleContext(state: workingState)
        let budget = TurnBudget.current

        continuation.yield(.assistantStart)

        // The wrap-up (D1) offers no tools and says why, so the model
        // answers from what the turn already has.
        var response = try await self.request(
            wrapUp == nil ? assembled.messages : Self.wrappingUp(assembled.messages),
            tools: wrapUp == nil ? assembled.tools : [],
            wrappingUp: wrapUp != nil,
            continuation: continuation
        )
        self.calibrate(assembled.allocation, fit: fit, after: response, wrapUp: wrapUp)
        var answersWithoutTools = wrapUp != nil
        if let failure = response.failure {
            // A request the model could not take is sent once more,
            // smaller (D3).
            let recovered = try await self.recover(
                from: failure,
                response,
                state: workingState,
                wrapUp: wrapUp,
                continuation: continuation
            )
            (response, workingState) = (recovered.response, recovered.state)
            answersWithoutTools = answersWithoutTools || recovered.withoutTools
        }

        if answersWithoutTools {
            return self.wrapUpOutcome(response, state: workingState, budget: budget, continuation: continuation)
        }

        let allToolCalls = response.toolCalls + response.preExecuted.map(\.call)
        let assistantMessage = Message.assistant(
            response.assistantText,
            toolCalls: allToolCalls
        )
        workingState.messages.append(assistantMessage)

        if let ended = await self.recordProviderRun(response, into: &workingState, budget: budget, continuation) {
            return ended
        }
        let modelWantsTools = !response.toolCalls.isEmpty
            && response.finishReason == .toolUse
        if !modelWantsTools {
            return StepOutcome(
                state: workingState,
                finishReason: response.finishReason,
                isTerminal: true
            )
        }

        let toolMessages = try await self.executeToolCalls(
            response.toolCalls,
            offered: assembled.tools.map(\.name),
            continuation: continuation
        )
        // Cancelled while tools ran: a call cut off mid-run reads as a
        // failure, but whether it took effect is unknown. End the run
        // without saving the step; its ledger records say so (G2).
        try Task.checkCancellation()
        workingState.messages.append(contentsOf: toolMessages)

        // H5: an answered `ask_user` ends the turn on its question. No
        // model call follows; the user's next message is the answer.
        if let ended = Self.endOnQuestion(response.toolCalls, toolMessages, workingState, response, continuation) {
            return ended
        }

        return StepOutcome(
            state: workingState,
            finishReason: response.finishReason,
            isTerminal: false
        )
    }

    /// Records the calls the provider ran itself, bounded the same way as
    /// results the agent runs. A provider that bounded the text it
    /// showed its model (see `FoundationModelsProvider`) used the same
    /// digest, so history records what the model read. Returns the
    /// step's end when one of them was an `ask_user` (H5): the provider
    /// ran it and the model went on, and the turn ends there anyway.
    private func recordProviderRun(
        _ response: ProviderStreamResponse,
        into state: inout AgentState,
        budget: TurnBudget?,
        _ continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async -> StepOutcome? {
        for entry in response.preExecuted {
            let text = await self.boundToolResult(Self.renderResult(entry.result), toolName: entry.call.name)
            state.messages.append(.tool(callId: entry.call.id, text: text))
        }
        budget?.recordToolCalls(response.preExecuted.map { ($0.call.name, $0.result.isError) })
        let ranHere = Array(state.messages.suffix(response.preExecuted.count))
        return Self.endOnQuestion(response.preExecuted.map(\.call), ranHere, state, response, continuation)
    }

    /// Ends the step on the question of an `ask_user` call that ran
    /// among `calls`, or returns nil. The question is shown unless the
    /// model's own reply already holds it.
    static func endOnQuestion(
        _ calls: [ToolCall],
        _ results: [Message],
        _ state: AgentState,
        _ response: ProviderStreamResponse,
        _ continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) -> StepOutcome? {
        guard let question = askedQuestion(calls: calls, results: results) else {
            return nil
        }
        if !response.assistantText.contains(question.text) {
            continuation.yield(.textDelta(question.text))
        }
        var ended = state
        ended.messages.append(Self.questionMessage(question))
        return StepOutcome(state: ended, finishReason: .endTurn, isTerminal: true)
    }

    /// The turn's closing message: the question, marked so an app can
    /// show the suggested answers.
    static func questionMessage(_ question: BuiltInTools.Question) -> Message {
        Message(
            role: .assistant,
            content: [.text(question.text)],
            metadata: [BuiltInTools.askedQuestionKey: .array(question.options.map(JSONValue.string))]
        )
    }

    /// The question of this step's first `ask_user` call that ran: its
    /// result is the tool's own answer, not a failure, a gate denial or
    /// a "not run" note.
    static func askedQuestion(calls: [ToolCall], results: [Message]) -> BuiltInTools.Question? {
        let resultText = Dictionary(
            results.compactMap { message in message.toolCallId.map { ($0, message.textContent) } },
            uniquingKeysWith: { first, _ in first }
        )
        for call in calls where call.name == BuiltInTools.askUserName {
            guard let text = resultText[call.id], text.contains("\"asked\"") else {
                continue
            }
            if let question = try? BuiltInTools.question(from: call.arguments) {
                return question
            }
        }
        return nil
    }

    /// Send one request for this step and count it against the turn.
    func request(
        _ messages: [Message],
        tools: [AnyTool],
        wrappingUp: Bool,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> ProviderStreamResponse {
        let budget = TurnBudget.current
        let response = try await self.streamProviderResponse(
            messages: messages,
            executableTools: tools,
            options: budget?.options(self.config.generationOptions, wrappingUp: wrappingUp)
                ?? self.config.generationOptions,
            continuation: continuation
        )
        budget?.recordCall(outputTokens: response.outputTokens)
        return response
    }

    /// `messages` with the wrap-up note added to the system message,
    /// or opening a new one.
    static func wrappingUp(_ messages: [Message]) -> [Message] {
        if let first = messages.first, first.role == .system {
            var noted = messages
            noted[0] = Message(
                role: .system,
                content: first.content + [.text("\n" + TurnLimits.wrapUpNote)],
                metadata: first.metadata,
                createdAt: first.createdAt
            )
            return noted
        }
        return [.system(TurnLimits.wrapUpNote)] + messages
    }

    /// The wrap-up always ends the turn with an answer. Tool calls it
    /// asks for anyway are not run and not saved, so history holds no
    /// call without a result; a wrap-up that said nothing answers with
    /// the fallback.
    private func wrapUpOutcome(
        _ response: ProviderStreamResponse,
        state: AgentState,
        budget: TurnBudget?,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) -> StepOutcome {
        var workingState = state
        var text = response.assistantText
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let fallback = budget?.limits.fallbackAnswer ?? TurnLimits.defaultFallbackAnswer
            continuation.yield(.textDelta(fallback))
            text = fallback
        }
        workingState.messages.append(.assistant(text))
        let reason: FinishReason = response.finishReason == .toolUse ? .endTurn : response.finishReason
        return StepOutcome(state: workingState, finishReason: reason, isTerminal: true)
    }

    /// Render a `ToolExecutionResult` back into a string suitable for
    /// embedding in a `tool` message's content.
    /// Provider-executed results take the same path as agent-executed
    /// ones, so a failure reads identically however it was produced.
    static func renderResult(_ result: ToolExecutionResult) -> String {
        ToolFailure.render(result)
    }

    private func buildProviderMessages(state: AgentState, systemPrompt: String?) -> [Message] {
        var result: [Message] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            result.append(.system(systemPrompt))
        }
        result.append(contentsOf: state.messages)
        return result
    }

    /// Tell the calibration what the request the assembler priced
    /// really cost, when the provider said (A1).
    /// A wrap-up's request carries a note the assembler never priced,
    /// and a failed one reports nothing, so neither is a sample.
    private func calibrate(
        _ allocation: ContextAllocation,
        fit: TokenCalibration.Fit?,
        after response: ProviderStreamResponse,
        wrapUp: TurnLimitReason?
    ) {
        guard wrapUp == nil, response.failure == nil, let fit, let actual = response.inputTokens,
              allocation.totalTokens > 0, let calibration = self.config.tokenCalibration else {
            return
        }
        calibration.record(calibrated: allocation.totalTokens, under: fit, actual: actual)
    }

    /// Build the request for this step.
    ///
    /// This is the only point in the loop where the system prompt, the
    /// tool set, and the message history are all in scope — which is
    /// why context budgeting belongs here rather than in middleware.
    /// Middleware runs strictly earlier, before the system prompt is
    /// prepended, and tool definitions never pass through `AgentState`
    /// at all.
    ///
    /// With no assembler configured the behaviour is unchanged from
    /// before this hook existed: prompt prepended, every tool sent.
    ///
    /// Offline (D5), tools that need the network are not offered and
    /// the system prompt says which and why.
    func assembleContext(state: AgentState) async -> AssembledContext {
        let (tools, systemPrompt) = self.reachableTools()
        guard let assembler = config.contextAssembler else {
            return AssembledContext(
                messages: self.buildProviderMessages(state: state, systemPrompt: systemPrompt),
                tools: tools,
                allocation: ContextAllocation()
            )
        }

        let configured = self.config.contextBudget ?? Self.derivedBudget(
            from: self.config.provider.capabilities
        )
        // Short of memory, a shorter prompt (D2).
        let budget = TurnBudget.current?.conditions
            .map { self.config.deviceAdaptation.budget(configured, under: $0) } ?? configured
        return await assembler.assemble(
            systemPrompt: systemPrompt,
            tools: tools,
            state: state,
            budget: budget
        )
    }

    /// The tools this turn can use and the system prompt to send with
    /// them: all of them, unless the turn's conditions say the device
    /// is offline and `DeviceAdaptation` withholds network tools then.
    private func reachableTools() -> (tools: [AnyTool], systemPrompt: String?) {
        guard let conditions = TurnBudget.current?.conditions,
              let note = self.config.deviceAdaptation.offlineNote(for: self.config.tools, under: conditions) else {
            return (self.config.tools, self.config.systemPrompt)
        }
        let tools = self.config.tools.filter { $0.definition.requiresNetwork != true }
        let prompt = [self.config.systemPrompt, note].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return (tools, prompt)
    }

    /// Fall back to the provider's own reported window when the caller
    /// didn't supply a budget.
    ///
    /// `effectiveContextTokens` prefers the usable figure over the
    /// advertised one, which matters on-device where the two can differ
    /// by more than an order of magnitude. When the provider reports
    /// nothing, pick a conservative window rather than an unbounded
    /// one — silently sending an unbounded request is the failure this
    /// whole mechanism exists to prevent.
    static func derivedBudget(from capabilities: ProviderCapabilities) -> ContextBudget {
        ContextBudget(total: capabilities.effectiveContextTokens ?? 8192)
    }

    /// The policy this agent digests tool results with, if any. See
    /// `AgentConfig.toolResultPolicy`.
    var resolvedToolResultPolicy: ToolResultPolicy? {
        if let policy = self.config.toolResultPolicy {
            return policy
        }
        guard self.config.contextAssembler != nil else {
            return nil
        }
        let budget = self.config.contextBudget ?? Self.derivedBudget(from: self.config.provider.capabilities)
        return ToolResultPolicy(budget: budget)
    }

    /// `text` as the conversation should keep it: whole when it fits,
    /// otherwise a digest with the full result saved by reference.
    ///
    /// The reader's own pages are already bounded and are never
    /// digested again, which would hand the model a reference to a
    /// reference.
    func boundToolResult(_ text: String, toolName: String) async -> String {
        guard let policy = self.resolvedToolResultPolicy, toolName != ReadToolResultTool.name else {
            return text
        }
        let readerAvailable = self.config.tool(named: ReadToolResultTool.name) != nil
        return await policy.bound(text, toolName: toolName, readerAvailable: readerAvailable)
    }
}
