#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import Halyard
    import Logging
    import Tracing

    private let structuredLogger = Logger(label: "com.halyard.agent.structured")

    // MARK: - Agent + structured response

    @available(iOS 26.0, macOS 26.0, *)
    extension Agent {
        /// Stream a structured response of type `Content`. Yields partial
        /// parses as the model generates (on `FoundationModelsProvider`
        /// only), any tool calls the provider resolves during
        /// generation, and concludes with `.finish(Content)`.
        ///
        /// Applies the agent's middleware lifecycle around the structured
        /// turn:
        /// - `beforeRun` runs once with the input messages
        /// - `beforeStep` runs once before the provider stream begins
        ///   (this is where `RAGMiddleware` injects recalled context)
        /// - `afterStep` runs once after the stream completes, with the
        ///   final structured response appended as a JSON-encoded
        ///   assistant message (this is where `HistoryMiddleware`
        ///   persists the turn)
        /// - `afterRun` runs once at the end with `.finish(.endTurn)`
        ///
        /// Provider-agnostic. Two paths internally:
        /// - `FoundationModelsProvider`: native guided generation via
        ///   `streamStructured(_:as:)`. Emits `.partial(snapshot)`s as
        ///   the model decodes the schema incrementally.
        /// - Any other `LLMProvider`: accumulates the provider's
        ///   `.textDelta` chunks, then decodes the final assistant text
        ///   as JSON via `GeneratedContent(json:)` + `Content.init(_:)`.
        ///   No `.partial` snapshots are emitted on this path — the
        ///   provider's text isn't a partial parse of the schema — so
        ///   consumers that render partials will only see `.finish` from
        ///   a non-FM provider.
        public func respond<Content: Generable & Sendable>(
            _ input: AgentInput,
            as type: Content.Type,
            transcriptText: (@Sendable (Content) -> String)? = nil
        ) -> AsyncThrowingStream<StructuredResponseEvent<Content>, any Error>
        where Content.PartiallyGenerated: Sendable {
            AsyncThrowingStream { continuation in
                let task = Task {
                    await withSpan(HalyardSemConv.Span.agentRespond, ofKind: .internal) { span in
                        span.attributes[HalyardSemConv.GenAI.system] =
                            self.config.provider.capabilities.modelIdentifier
                        span.attributes[HalyardSemConv.GenAI.requestModel] =
                            self.config.provider.capabilities.modelIdentifier
                        span.attributes[HalyardSemConv.GenAI.operationName] = "structured_output"
                        if let threadId = self.config.threadId {
                            span.attributes[HalyardSemConv.Halyard.threadId] = threadId
                        }
                        await self.runStructuredHandlingErrors(
                            input: input,
                            type: type,
                            transcriptText: transcriptText,
                            continuation: continuation
                        )
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        // MARK: Internal

        private func runStructuredHandlingErrors<Content: Generable & Sendable>(
            input: AgentInput,
            type: Content.Type,
            transcriptText: (@Sendable (Content) -> String)?,
            continuation: AsyncThrowingStream<StructuredResponseEvent<Content>, any Error>.Continuation
        ) async where Content.PartiallyGenerated: Sendable {
            do {
                try await self.runStructured(
                    input: input,
                    type: type,
                    transcriptText: transcriptText,
                    continuation: continuation
                )
            } catch is CancellationError {
                continuation.finish(throwing: AgentError.cancelled)
            } catch let error as AgentError {
                continuation.finish(throwing: error)
            } catch {
                continuation.finish(
                    throwing: AgentError.providerFailed(
                        "Agent.respond failed",
                        underlying: ErrorBox(error)
                    )
                )
            }
        }

        private func runStructured<Content: Generable & Sendable>(
            input: AgentInput,
            type: Content.Type,
            transcriptText: (@Sendable (Content) -> String)?,
            continuation: AsyncThrowingStream<StructuredResponseEvent<Content>, any Error>.Continuation
        ) async throws where Content.PartiallyGenerated: Sendable {
            let threadId = self.config.threadId ?? UUID().uuidString
            var state = AgentState(threadId: threadId, messages: Self.messages(from: input))

            // Apply lifecycle prefix: beforeRun + beforeStep. Mirrors
            // the chat agent loop so RAGMiddleware / HistoryMiddleware
            // see the same shape they always do.
            state = try await self.applyMiddleware(state) { mw, current in
                try await mw.beforeRun(current)
            }
            state = try await self.applyMiddleware(state) { mw, current in
                try await mw.beforeStep(current)
            }

            let providerMessages = self.buildProviderMessages(state: state)
            let finalContent: Content? =
                if let fmProvider = self.config.provider as? FoundationModelsProvider {
                    try await Self.consumeFoundationModelsStructured(
                        provider: fmProvider,
                        messages: providerMessages,
                        type: type,
                        state: &state,
                        continuation: continuation
                    )
                } else {
                    try await self.consumeGenericStructured(
                        messages: providerMessages,
                        type: type,
                        state: &state,
                        continuation: continuation
                    )
                }

            // Append the final structured response so HistoryMiddleware
            // captures it on `afterStep`. Two shapes:
            //  - `transcriptText` supplied → render prose (typically the
            //    user-visible acknowledgement + a brief inventory of the
            //    structured payload). Use this when the persisted turn
            //    will be replayed to the model on the next turn — JSON
            //    is a much weaker grounding surface than English for
            //    follow-up reasoning ("make them gluten-free" needs an
            //    antecedent it can read).
            //  - omitted → JSON-encode via `encodeFinal`. Backward-
            //    compatible default; appropriate when the transcript is
            //    consumed by something that re-decodes the schema, not
            //    by an LLM that needs to read it.
            if let final = finalContent {
                let text: String =
                    if let transcriptText {
                        transcriptText(final)
                    } else {
                        Self.encodeFinal(final)
                    }
                let preview = text.count > 200
                    ? String(text.prefix(200)) + "…(\(text.count) chars)"
                    : text
                let shape = transcriptText == nil ? "json" : "prose"
                structuredLogger.info(
                    "[respond] persist-transcript thread=\(state.threadId) shape=\(shape) text=\"\(preview)\""
                )
                state.messages.append(.assistant(text))
            }

            state = try await self.applyMiddleware(state) { mw, current in
                try await mw.afterStep(current)
            }
            let finalEvent = AgentEvent.finish(.endTurn)
            state = try await self.applyMiddleware(state) { mw, current in
                try await mw.afterRun(current, finalEvent: finalEvent)
            }
            // Yield `.finish` ONLY after `afterStep` / `afterRun` have
            // completed (so HistoryMiddleware has flushed to storage).
            // Yielding earlier and letting the consumer break out of
            // the iterator races the persistence task to cancellation
            // and silently loses the turn.
            if let final = finalContent {
                structuredLogger.info(
                    "[respond] yield-finish thread=\(state.threadId) state.messages.count=\(state.messages.count)"
                )
                continuation.yield(.finish(final))
            }
            continuation.finish()
        }

        /// Consume FoundationModels' native guided-generation stream —
        /// the fast path, with mid-flight `.partial` snapshots.
        private static func consumeFoundationModelsStructured<Content: Generable & Sendable>(
            provider: FoundationModelsProvider,
            messages: [Message],
            type: Content.Type,
            state: inout AgentState,
            continuation: AsyncThrowingStream<StructuredResponseEvent<Content>, any Error>.Continuation
        ) async throws -> Content? where Content.PartiallyGenerated: Sendable {
            var finalContent: Content?
            for try await event in provider.streamStructured(messages: messages, as: type) {
                switch event {
                case .partial:
                    continuation.yield(event)
                case let .toolCallExecuted(call, result):
                    Self.recordToolCall(call: call, result: result, in: &state)
                    continuation.yield(event)
                case let .finish(content):
                    // DO NOT yield `.finish` here. The caller breaks out
                    // of the iterator on `.finish`, which drops the
                    // stream's continuation and triggers the
                    // `onTermination { task.cancel() }` set on the
                    // outer `AsyncThrowingStream`. That cancellation
                    // races with the persistence + `afterStep` block at
                    // the bottom of `runStructured` and frequently wins
                    // — so the HistoryMiddleware write to GRDB never
                    // completes, and the next turn loads an empty
                    // transcript. Capture the content here; `runStructured`
                    // yields `.finish` only after persistence is done.
                    finalContent = content
                }
            }
            return finalContent
        }

        /// Consume any `LLMProvider`'s `.textDelta` stream and JSON-decode
        /// the accumulated text into `Content` via `GeneratedContent`.
        ///
        /// Forwards `.toolCallExecuted` events through to the structured
        /// stream so providers that resolve tools server-side (e.g.
        /// `NioraServerProvider`) surface the same UX shape as the FM
        /// fast path. Other `ProviderEvent`s are framing-only and don't
        /// have a `StructuredResponseEvent` equivalent — silently
        /// dropped. No `.partial` snapshots fire on this path.
        private func consumeGenericStructured<Content: Generable & Sendable>(
            messages: [Message],
            type: Content.Type,
            state: inout AgentState,
            continuation: AsyncThrowingStream<StructuredResponseEvent<Content>, any Error>.Continuation
        ) async throws -> Content? where Content.PartiallyGenerated: Sendable {
            // Derive a JSONSchema from `Content.generationSchema` and inject
            // it into `responseFormat` so cloud/MLX/Ollama providers can
            // request structured output server-side. Without this they'd
            // see a free-text request and the JSON decode below would fail
            // on prose.
            //
            // Caller-supplied `responseFormat` wins — keep the override
            // path open for tests and for callers that want to use `.json`
            // (free-form JSON) instead of a strict schema.
            var options = self.config.generationOptions
            options.responseFormat = options.responseFormat ?? Self.deriveResponseFormat(for: type)
            let stream = self.config.provider.stream(
                messages: messages,
                tools: [],
                options: options
            )
            var accumulated = ""
            for try await event in stream {
                try Task.checkCancellation()
                switch event {
                case let .textDelta(chunk):
                    accumulated += chunk
                case let .toolCallExecuted(call, result):
                    Self.recordToolCall(call: call, result: result, in: &state)
                    continuation.yield(.toolCallExecuted(call: call, result: result))
                case .messageStart, .toolCallStart, .toolCallDelta, .toolCallEnd, .usage, .messageStop:
                    // Framing / token-usage events have no
                    // `StructuredResponseEvent` analogue; the final-text
                    // decode below is what carries the contract.
                    continue
                }
            }

            let trimmed = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw AgentError.providerFailed(
                    "Provider yielded no text for Agent.respond(_:as: \(type)) — " +
                        "structured-output decode needs at least one .textDelta.",
                    underlying: nil
                )
            }
            do {
                let generated = try GeneratedContent(json: trimmed)
                return try Content(generated)
                // Same persistence-race rule as the FM path: do NOT
                // yield `.finish` here. `runStructured` yields it after
                // `afterStep` has actually completed the GRDB write.
            } catch {
                throw AgentError.providerFailed(
                    "Failed to decode \(type) from provider text: \(error)",
                    underlying: ErrorBox(error)
                )
            }
        }

        // MARK: Helpers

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

        private func buildProviderMessages(state: AgentState) -> [Message] {
            var result: [Message] = []
            if let systemPrompt = self.config.systemPrompt, !systemPrompt.isEmpty {
                result.append(.system(systemPrompt))
            }
            result.append(contentsOf: state.messages)
            return result
        }

        private static func messages(from input: AgentInput) -> [Message] {
            switch input {
            case let .message(value): [value]
            case let .messages(values): values
            }
        }

        /// Append an assistant tool-call + tool-result pair to the
        /// state so HistoryMiddleware persists the call on this turn.
        /// Mirrors what the chat agent loop's tool execution path
        /// records.
        private static func recordToolCall(
            call: ToolCall,
            result: ToolExecutionResult,
            in state: inout AgentState
        ) {
            state.messages.append(.assistant("", toolCalls: [call]))
            let payload = Self.renderJSONValue(result.output)
            state.messages.append(.tool(callId: call.id, text: payload))
        }

        private static func encodeFinal(_ value: some Generable) -> String {
            // Generable provides `generatedContent.jsonString`, the
            // canonical JSON shape FM uses internally. Avoids needing
            // an Encodable conformance the consumer's @Generable type
            // may not have.
            value.generatedContent.jsonString
        }

        /// Build an Halyard `ResponseFormat` from a `Generable` type's
        /// `generationSchema`. Used by `consumeGenericStructured` to
        /// request schema-conforming output from non-FoundationModels
        /// providers (cloud completions endpoints, MLX, Ollama).
        ///
        /// Three-step fallback so the strongest available form always
        /// wins:
        ///   1. Encode `GenerationSchema` to JSON, decode through Halyard's
        ///      typed `JSONSchema`. Best — providers can inspect the
        ///      typed model.
        ///   2. If typed decode fails (FM emits `$ref` / `$defs` for
        ///      nested Generables, or a feature outside Halyard's enum),
        ///      decode the same JSON as a generic `JSONValue` and
        ///      return `.rawSchema(...)`. Providers serialize it
        ///      verbatim into their vendor-specific schema slot —
        ///      schema enforcement is preserved.
        ///   3. If even raw decoding fails (shouldn't happen — FM
        ///      emits valid JSON), fall back to `.json` (free-form
        ///      JSON). The provider still asks for JSON, just without
        ///      a schema. Better than prose.
        private static func deriveResponseFormat<Content: Generable>(
            for _: Content.Type
        ) -> ResponseFormat {
            let encoded: Data
            do {
                encoded = try JSONEncoder().encode(Content.generationSchema)
            } catch {
                return .json
            }
            if let typed = try? JSONDecoder().decode(JSONSchema.self, from: encoded) {
                return .schema(typed)
            }
            if let raw = try? JSONDecoder().decode(JSONValue.self, from: encoded) {
                return .rawSchema(raw)
            }
            return .json
        }

        private static func renderJSONValue(_ value: JSONValue) -> String {
            guard let data = try? value.canonicalData(),
                  let json = String(data: data, encoding: .utf8) else {
                return "{}"
            }
            return json
        }
    }

#endif
