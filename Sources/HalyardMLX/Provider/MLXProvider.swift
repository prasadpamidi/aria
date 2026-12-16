#if HALYARD_MLX
    import CoreImage
    import Foundation
    // The provider streaming + tool-bridging logic legitimately runs a bit
    // long here; the struct body is already exempt from `type_body_length`
    // below, and splitting the file would just scatter one cohesive unit.
    // swiftlint:disable file_length
    import Halyard
    import MLXLMCommon
    import os

    // MARK: - MLXProvider

    // swiftlint:disable type_body_length

    /// `LLMProvider` backed by MLX (`mlx-swift-lm`). Streams from a
    /// pre-loaded `ModelContainer` cached in an `MLXModelStore`.
    ///
    /// One `MLXProvider` is bound to a single Hugging Face model id at
    /// construction time. To switch models per conversation, hold a
    /// shared `MLXModelStore` and instantiate a new provider for each
    /// model — the store ensures the underlying weights are loaded once
    /// and reused across providers.
    ///
    /// Tools registered via the agent layer are forwarded to the chat
    /// template as OpenAI-style `ToolSpec`s (see `MLXToolBridge`). When
    /// the provider's bound capabilities advertise `supportsTools = false`
    /// (for models whose chat template doesn't understand tools) the
    /// tool list is dropped silently and the run proceeds text-only.
    public struct MLXProvider: LLMProvider {
        // MARK: Lifecycle

        public init(
            capabilities: MLXModelCapabilities,
            store: MLXModelStore,
            defaultInstructions: String? = nil,
            generationParameters: GenerateParameters = GenerateParameters(),
            reusesPromptPrefix: Bool = true
        ) {
            self.prefixCache = reusesPromptPrefix ? MLXPrefixCache() : nil
            self.modelCapabilities = capabilities
            self.store = store
            self.defaultInstructions = defaultInstructions
            self.generationParameters = generationParameters
            self.capabilities = ProviderCapabilities(
                modelIdentifier: capabilities.id,
                supportsStreaming: true,
                supportsToolUse: capabilities.supportsTools,
                supportsParallelToolCalls: false,
                supportsVision: capabilities.supportsVision,
                supportsAudio: false,
                supportsStructuredOutput: false,
                supportsSystemPrompt: true,
                maxContextTokens: capabilities.contextWindow
            )
        }

        // MARK: Public

        public let capabilities: ProviderCapabilities

        /// Prefill tokens skipped and paid by this provider so far (H4).
        public var promptPrefixTotals: (reused: Int, prefilled: Int) {
            self.prefixCache?.totals ?? (0, 0)
        }

        public func stream(
            messages: [Halyard.Message],
            tools: [ToolDefinition],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            // This is the dynamically-dispatched protocol method, so
            // it MUST consume `tools`. The `executableTools` overload
            // below lives on a protocol extension and would never
            // reach us via `any LLMProvider` dispatch — its
            // `executableTools` would silently be lost. Forwarding
            // through here means the agent always sees its tools.
            self.streamCore(messages: messages, toolDefinitions: tools, options: options)
        }

        public func stream(
            messages: [Halyard.Message],
            executableTools: [AnyTool],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            // Direct callers (i.e. consumers using `MLXProvider`
            // concretely rather than through `any LLMProvider`) reach
            // this overload via static dispatch. Funnel through the
            // same path as the protocol method.
            self.stream(
                messages: messages,
                tools: executableTools.map(\.definition),
                options: options
            )
        }

        // MARK: Internal

        /// The request's options win over the provider's defaults: an
        /// agent's `maxTokens` (or temperature, topP) reaches the model.
        /// Before A6 they were ignored and every reply ran uncapped.
        static func parameters(
            _ base: GenerateParameters,
            applying options: Halyard.GenerationOptions
        ) -> GenerateParameters {
            var parameters = base
            if let maxTokens = options.maxTokens {
                parameters.maxTokens = maxTokens
            }
            if let temperature = options.temperature {
                parameters.temperature = Float(temperature)
            }
            if let topP = options.topP {
                parameters.topP = Float(topP)
            }
            return parameters
        }

        // MARK: Private

        private static let logger = Logger(
            subsystem: "com.halyard.mlx",
            category: "provider"
        )

        private let modelCapabilities: MLXModelCapabilities
        private let store: MLXModelStore
        private let defaultInstructions: String?
        private let generationParameters: GenerateParameters
        /// H4: the last prompt's KV cache, so a follow-up request
        /// prefills only its new suffix. One per provider, so one per
        /// chat when each chat has its own provider.
        private let prefixCache: MLXPrefixCache?

        /// Default path used for every non-Gemma-4 model: hand
        /// `mlx-swift-lm` `Chat.Message`s and let its
        /// `MessageGenerator` translate.
        private static func chatUserInput(
            from messages: [Halyard.Message],
            defaultInstructions: String?,
            toolDefinitions: [ToolDefinition]
        ) throws -> UserInput {
            var chat: [Chat.Message] = []
            var instructionsParts: [String] = []
            if let defaultInstructions, !defaultInstructions.isEmpty {
                instructionsParts.append(defaultInstructions)
            }
            for message in messages {
                switch message.role {
                case .system:
                    if !message.textContent.isEmpty {
                        instructionsParts.append(message.textContent)
                    }
                case .user:
                    chat.append(.user(
                        message.textContent,
                        images: Self.images(in: message)
                    ))
                case .assistant:
                    chat.append(.assistant(message.textContent))
                case .tool:
                    chat.append(.tool(message.textContent))
                }
            }
            if !instructionsParts.isEmpty {
                chat.insert(
                    .system(instructionsParts.joined(separator: "\n\n")),
                    at: 0
                )
            }
            // Use the chat-specific init: it walks the messages and
            // populates `UserInput.images`. The `init(prompt:...)`
            // overload leaves `images` empty on the `.chat` branch
            // (its `prompt.didSet` doesn't run inside init — the
            // library author's own comment), so VLM processors like
            // Gemma 4 see `input.images.isEmpty == true` and skip
            // image-token expansion, leaving the model effectively
            // blind to the attached image.
            return UserInput(
                chat: chat,
                tools: MLXToolBridge.toolSpecs(fromDefinitions: toolDefinitions)
            )
        }

        /// OpenAI Chat Completions–shaped user input for families
        /// whose chat template iterates `message.tool_calls` and
        /// `message.tool_call_id`. Bypasses `Chat.Message` (no
        /// `tool_calls` field) and `mlx-swift-lm`'s built-in
        /// `MessageGenerator`s (which drop tool_calls). Covers
        /// Gemma 4 and Qwen 3.5 VL; both consume the same dict
        /// shape modulo the order of user-content parts.
        private static func openAIToolUserInput(
            from messages: [Halyard.Message],
            capabilities: MLXModelCapabilities,
            defaultInstructions: String?,
            toolDefinitions: [ToolDefinition]
        ) -> UserInput {
            var raw: [MLXLMCommon.Message] = []
            var instructionsParts: [String] = []
            if let defaultInstructions, !defaultInstructions.isEmpty {
                instructionsParts.append(defaultInstructions)
            }
            for message in messages where message.role == .system {
                if !message.textContent.isEmpty {
                    instructionsParts.append(message.textContent)
                }
            }
            if !instructionsParts.isEmpty {
                raw.append([
                    "role": "system",
                    "content": instructionsParts.joined(separator: "\n\n")
                ])
            }

            var allImages: [UserInput.Image] = []
            for message in messages where message.role != .system {
                allImages.append(contentsOf: Self.images(in: message))
                raw.append(Self.openAIMessage(from: message, capabilities: capabilities))
            }

            return UserInput(
                prompt: .messages(raw),
                images: allImages,
                tools: MLXToolBridge.toolSpecs(fromDefinitions: toolDefinitions)
            )
        }

        /// Convert one `Halyard.Message` into the OpenAI Chat
        /// Completions dict shape. User content gets the
        /// typed-parts array (so `[{type:"image"}]` triggers
        /// image-token expansion); assistant tool calls land in a
        /// `tool_calls` array; tool messages carry `tool_call_id`.
        private static func openAIMessage(
            from message: Halyard.Message,
            capabilities: MLXModelCapabilities
        ) -> MLXLMCommon.Message {
            switch message.role {
            case .user:
                return self.openAIUserMessage(from: message, capabilities: capabilities)
            case .assistant:
                return self.openAIAssistantMessage(from: message)
            case .tool:
                var dict: MLXLMCommon.Message = [
                    "role": "tool",
                    "content": message.textContent
                ]
                if let callId = message.toolCallId {
                    dict["tool_call_id"] = callId
                }
                return dict
            case .system:
                // Caller filters system messages into instructionsParts.
                return ["role": "system", "content": message.textContent]
            }
        }

        private static func openAIUserMessage(
            from message: Halyard.Message,
            capabilities: MLXModelCapabilities
        ) -> MLXLMCommon.Message {
            let imageParts: [[String: any Sendable]] = message.content.compactMap { part in
                if case .image = part {
                    return ["type": "image"]
                }
                return nil
            }
            let textPart: [String: any Sendable] = [
                "type": "text",
                "text": message.textContent
            ]
            // Qwen 3.5 VL's `Qwen2VLMessageGenerator` emits text
            // first then images; Gemma 4's chat template iterates
            // the content array in order and emits an `<|image|>`
            // marker on every image part — image-first matches the
            // ordering its template expects.
            let contentParts: [[String: any Sendable]] =
                if capabilities.usesGemma4ToolFormat {
                    imageParts + [textPart]
                } else {
                    [textPart] + imageParts
                }
            return ["role": "user", "content": contentParts]
        }

        private static func openAIAssistantMessage(
            from message: Halyard.Message
        ) -> MLXLMCommon.Message {
            var dict: MLXLMCommon.Message = [
                "role": "assistant",
                "content": message.textContent
            ]
            if !message.toolCalls.isEmpty {
                dict["tool_calls"] = message.toolCalls.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": [
                            "name": call.name,
                            "arguments": Self.argumentsForChatTemplate(call.arguments)
                        ] as [String: any Sendable]
                    ] as [String: any Sendable]
                }
            }
            return dict
        }

        /// Render `JSONValue` into the loosely-typed `Any` shape the
        /// chat template's `format_argument` macro can iterate. The
        /// template inspects whether a value is a string vs. mapping
        /// vs. sequence, so we hand it plain Foundation types.
        private static func argumentsForChatTemplate(
            _ value: Halyard.JSONValue
        ) -> any Sendable {
            switch value {
            case .null: NSNull()
            case let .bool(bool): bool
            case let .integer(int): int
            case let .number(double): double
            case let .string(string): string
            case let .array(values):
                values.map(Self.argumentsForChatTemplate(_:))
            case let .object(values):
                values.mapValues(Self.argumentsForChatTemplate(_:))
            }
        }

        /// Pull every `ContentPart.image` off a `Message` and convert
        /// to `MLXLMCommon.UserInput.Image`. Halyard's data and url
        /// sources map directly; identifier sources fall through to
        /// the consumer (we'd need a platform-specific resolver to
        /// expand them). `CIImage(data:)` decodes JPEG / HEIC / PNG
        /// natively, so we hand that straight to MLX without a
        /// CGImage round-trip — the prior round-trip was creating a
        /// fresh `CIContext` per image and silently dropping any
        /// `createCGImage` failure under memory pressure.
        private static func images(in message: Halyard.Message) -> [UserInput.Image] {
            var result: [UserInput.Image] = []
            for part in message.content {
                guard case let .image(image) = part else {
                    continue
                }
                switch image.source {
                case let .data(data, mimeType):
                    if let ciImage = CIImage(data: data) {
                        result.append(.ciImage(ciImage))
                    } else {
                        Self.logger.error(
                            "Failed to decode image data: \(data.count) bytes, mime=\(mimeType)"
                        )
                    }
                case let .url(url):
                    result.append(.url(url))
                case .identifier:
                    // Identifier resolution requires platform context
                    // (e.g. PHAsset on Apple). Skipped here so the
                    // provider doesn't pull in PhotosUI; consumers
                    // resolve to data() before passing the message.
                    continue
                }
            }
            return result
        }

        /// Forward parser events into the provider's continuation,
        /// mirroring the dispatch the main generation loop performs
        /// for `Generation` events. Both `Gemma4ToolCallStreamParser`
        /// and `Llama3ToolCallStreamParser` have the same event
        /// shape (`textDelta(String) | toolCall(Halyard.ToolCall)`), so
        /// we pre-flatten them to a tuple here and avoid a second
        /// copy of the loop body for each parser kind.
        private static func dispatch(
            parserEvents: [(String?, Halyard.ToolCall?)],
            continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation,
            pendingToolCalls: inout [Halyard.ToolCall]
        ) {
            for (text, call) in parserEvents {
                if let text, !text.isEmpty {
                    continuation.yield(.textDelta(text))
                }
                if let call {
                    pendingToolCalls.append(call)
                    continuation.yield(.toolCallStart(call))
                    continuation.yield(.toolCallEnd(id: call.id))
                }
            }
        }

        private static func flatten(
            _ events: [Gemma4ToolCallStreamParser.Event]
        ) -> [(String?, Halyard.ToolCall?)] {
            events.map { event in
                switch event {
                case let .textDelta(text): (text, nil)
                case let .toolCall(call): (nil, call)
                }
            }
        }

        private static func flatten(
            _ events: [Llama3ToolCallStreamParser.Event]
        ) -> [(String?, Halyard.ToolCall?)] {
            events.map { event in
                switch event {
                case let .textDelta(text): (text, nil)
                case let .toolCall(call): (nil, call)
                }
            }
        }

        private static func flatten(
            _ events: [QwenToolCallStreamParser.Event]
        ) -> [(String?, Halyard.ToolCall?)] {
            events.map { event in
                switch event {
                case let .textDelta(text): (text, nil)
                case let .toolCall(call): (nil, call)
                }
            }
        }

        private static func flatten(
            _ events: [LFM2ToolCallStreamParser.Event]
        ) -> [(String?, Halyard.ToolCall?)] {
            events.map { event in
                switch event {
                case let .textDelta(text): (text, nil)
                case let .toolCall(call): (nil, call)
                }
            }
        }

        /// Convert Halyard's `[Message]` history into `MLXLMCommon.UserInput`.
        /// System messages collapse into a single instructions message
        /// (combined with `defaultInstructions`); user/assistant/tool
        /// messages map one-for-one to `Chat.Message`. When `Halyard`
        /// `ContentPart.image` parts are present on a user message,
        /// they're converted to `MLXLMCommon.UserInput.Image` and
        /// attached to that message's `images:`. Vision-only parts
        /// the model doesn't understand are silently dropped — the
        /// chat agent and provider stay decoupled.
        private func userInput(
            from messages: [Halyard.Message],
            defaultInstructions: String?,
            toolDefinitions: [ToolDefinition]
        ) throws -> UserInput {
            // Some chat templates (Gemma 4, Qwen 3.5 VL) only render
            // prior tool round-trips when the assistant message
            // carries `tool_calls` and the tool message carries
            // `tool_call_id` (OpenAI Chat Completions shape).
            // `mlx-swift-lm`'s built-in `MessageGenerator`s emit only
            // `{role, content}` dicts and drop `tool_calls` on the
            // floor, so the model never sees its prior call or the
            // response and loops on the same tool. Build raw
            // `[MLXLMCommon.Message]` dicts directly for those
            // families.
            if self.modelCapabilities.requiresOpenAIToolShape {
                return Self.openAIToolUserInput(
                    from: messages,
                    capabilities: self.modelCapabilities,
                    defaultInstructions: defaultInstructions,
                    toolDefinitions: toolDefinitions
                )
            }
            return try Self.chatUserInput(
                from: messages,
                defaultInstructions: defaultInstructions,
                toolDefinitions: toolDefinitions
            )
        }

        private func streamCore(
            messages: [Halyard.Message],
            toolDefinitions: [ToolDefinition],
            options: Halyard.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            let parameters = Self.parameters(self.generationParameters, applying: options)
            return AsyncThrowingStream { continuation in
                let task = Task {
                    await self.runHandlingErrors(
                        messages: messages,
                        toolDefinitions: toolDefinitions,
                        parameters: parameters,
                        continuation: continuation
                    )
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        private func runHandlingErrors(
            messages: [Halyard.Message],
            toolDefinitions: [ToolDefinition],
            parameters: GenerateParameters,
            continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
        ) async {
            do {
                try await self.run(
                    messages: messages,
                    toolDefinitions: toolDefinitions,
                    parameters: parameters,
                    continuation: continuation
                )
            } catch is CancellationError {
                continuation.finish(throwing: AgentError.cancelled)
            } catch let error as AgentError {
                continuation.finish(throwing: error)
            } catch {
                continuation.finish(
                    throwing: AgentError.providerFailed(
                        "MLXProvider stream failed",
                        underlying: ErrorBox(error)
                    )
                )
            }
        }

        private func run(
            messages: [Halyard.Message],
            toolDefinitions: [ToolDefinition],
            parameters: GenerateParameters,
            continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
        ) async throws {
            let container = try await self.store.container(
                for: self.modelCapabilities.id,
                kind: self.modelCapabilities.kind,
                toolCallFormat: self.modelCapabilities.toolCallFormat
            )
            let toolsForModel = self.modelCapabilities.supportsTools ? toolDefinitions : []
            let userInput = try self.userInput(
                from: messages,
                defaultInstructions: self.defaultInstructions,
                toolDefinitions: toolsForModel
            )
            let lmInput = try await container.prepare(input: userInput)
            // What the model actually reads, after the chat template.
            //
            // Everything upstream — the assembler's budget, the
            // inspector's "tools sent" list — describes the request Halyard
            // *composed*. The template is what turns that into tokens,
            // and it alone decides whether the tool list reaches the
            // prompt: LFM2's folds tools into the system message, Qwen's
            // emits a separate block, and a family whose flags are wrong
            // renders none of it silently.
            //
            // Without this, "the model ignored a tool it was given" is
            // unanswerable from a trace — nothing distinguishes a model
            // that ignored its tools from one never shown them.
            Self.logger.debug(
                """
                templated prompt model=\(self.modelCapabilities.id, privacy: .public) \
                toolsPassed=\(toolsForModel.count) \
                promptTokens=\(lmInput.text.tokens.size, privacy: .public)
                """
            )
            guard let prefixCache = self.prefixCache, self.modelCapabilities.kind == .textOnly else {
                let generation = try await container.generate(
                    input: lmInput,
                    parameters: parameters
                )
                try await self.consume(
                    generation: generation,
                    continuation: continuation,
                    reusedPromptTokens: nil
                )
                return
            }
            // H4: prefill only what the last prompt didn't already hold.
            let (generation, checkout) = try await container.perform(nonSendable: lmInput) { context, lmInput in
                let checkout = prefixCache.checkOut(input: lmInput, context: context, parameters: parameters)
                let stream = try MLXLMCommon.generate(
                    input: checkout?.input ?? lmInput,
                    cache: checkout?.cache,
                    parameters: parameters,
                    context: context
                )
                return (stream, checkout.map(SendableCheckout.init))
            }
            do {
                try await self.consume(
                    generation: generation,
                    continuation: continuation,
                    reusedPromptTokens: checkout?.value.reused
                )
            } catch {
                if checkout != nil {
                    prefixCache.release()
                }
                throw error
            }
            // `consume` returns only when the generation stream ended:
            // a reply cut short throws above. Don't test
            // `Task.isCancelled` here: finishing the provider stream
            // ends the consumer's iteration, which cancels this task
            // even after a complete reply, so that check dropped every
            // cache (the first H4 Mac run reused 0 tokens).
            if let checkout {
                let kept = prefixCache.checkIn(checkout.value)
                Self.logger.debug(
                    """
                    prefix cache model=\(self.modelCapabilities.id, privacy: .public) \
                    prompt=\(checkout.value.promptTokens.count, privacy: .public) \
                    reused=\(checkout.value.reused, privacy: .public) kept=\(kept, privacy: .public)
                    """
                )
            }
        }

        /// Pump events from `mlx-swift-lm`'s `Generation` stream into
        /// the provider's continuation. Some model families emit
        /// tool calls in formats `mlx-swift-lm`'s built-in
        /// `ToolCallProcessor` doesn't fully cover — for those we
        /// tee `.chunk` text through a family-specific stream
        /// parser to recover the calls before they leak as visible
        /// text. Currently covered: Gemma 4, Llama 3.x.
        private func consume(
            generation: AsyncStream<Generation>,
            continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation,
            reusedPromptTokens: Int?
        ) async throws {
            let messageId = UUID().uuidString
            continuation.yield(.messageStart(messageId: messageId))

            var pendingToolCalls: [Halyard.ToolCall] = []
            var gemma4Parser: Gemma4ToolCallStreamParser? =
                self.modelCapabilities.usesGemma4ToolFormat
                    ? Gemma4ToolCallStreamParser()
                    : nil
            var llama3Parser: Llama3ToolCallStreamParser? =
                self.modelCapabilities.usesLlama3ToolFormat
                    ? Llama3ToolCallStreamParser()
                    : nil
            var qwenParser: QwenToolCallStreamParser? =
                self.modelCapabilities.usesQwenToolFormat
                    ? QwenToolCallStreamParser()
                    : nil
            var lfm2Parser: LFM2ToolCallStreamParser? =
                self.modelCapabilities.usesLFM2ToolFormat
                    ? LFM2ToolCallStreamParser()
                    : nil

            for await event in generation {
                try Task.checkCancellation()
                if let reused = reusedPromptTokens, case let .info(info) = event {
                    // H4: the prefill ran over the suffix only; report the
                    // whole prompt and how much of it the cache held.
                    continuation.yield(.usage(TokenUsage(
                        inputTokens: info.promptTokenCount + reused,
                        outputTokens: info.generationTokenCount,
                        cacheReadTokens: reused
                    )))
                    continue
                }
                self.handle(
                    event: event,
                    gemma4Parser: &gemma4Parser,
                    llama3Parser: &llama3Parser,
                    qwenParser: &qwenParser,
                    lfm2Parser: &lfm2Parser,
                    pendingToolCalls: &pendingToolCalls,
                    continuation: continuation
                )
            }

            if var parser = gemma4Parser {
                Self.dispatch(
                    parserEvents: Self.flatten(parser.flush()),
                    continuation: continuation,
                    pendingToolCalls: &pendingToolCalls
                )
            }
            if var parser = llama3Parser {
                Self.dispatch(
                    parserEvents: Self.flatten(parser.flush()),
                    continuation: continuation,
                    pendingToolCalls: &pendingToolCalls
                )
            }
            if var parser = qwenParser {
                Self.dispatch(
                    parserEvents: Self.flatten(parser.flush()),
                    continuation: continuation,
                    pendingToolCalls: &pendingToolCalls
                )
            }
            if var parser = lfm2Parser {
                Self.dispatch(
                    parserEvents: Self.flatten(parser.flush()),
                    continuation: continuation,
                    pendingToolCalls: &pendingToolCalls
                )
            }

            let finishReason: FinishReason = pendingToolCalls.isEmpty ? .endTurn : .toolUse
            continuation.yield(.messageStop(finishReason))
            continuation.finish()
        }

        private func handle(
            event: Generation,
            gemma4Parser: inout Gemma4ToolCallStreamParser?,
            llama3Parser: inout Llama3ToolCallStreamParser?,
            qwenParser: inout QwenToolCallStreamParser?,
            lfm2Parser: inout LFM2ToolCallStreamParser?,
            pendingToolCalls: inout [Halyard.ToolCall],
            continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
        ) {
            switch event {
            case let .chunk(text):
                // Family-specific parsers are mutually exclusive
                // (a model belongs to one family). Check in order;
                // fall through to a raw textDelta when none matches.
                if var parser = gemma4Parser {
                    let parserEvents = parser.process(text)
                    gemma4Parser = parser
                    Self.dispatch(
                        parserEvents: Self.flatten(parserEvents),
                        continuation: continuation,
                        pendingToolCalls: &pendingToolCalls
                    )
                } else if var parser = llama3Parser {
                    let parserEvents = parser.process(text)
                    llama3Parser = parser
                    Self.dispatch(
                        parserEvents: Self.flatten(parserEvents),
                        continuation: continuation,
                        pendingToolCalls: &pendingToolCalls
                    )
                } else if var parser = qwenParser {
                    let parserEvents = parser.process(text)
                    qwenParser = parser
                    Self.dispatch(
                        parserEvents: Self.flatten(parserEvents),
                        continuation: continuation,
                        pendingToolCalls: &pendingToolCalls
                    )
                } else if var parser = lfm2Parser {
                    let parserEvents = parser.process(text)
                    lfm2Parser = parser
                    Self.dispatch(
                        parserEvents: Self.flatten(parserEvents),
                        continuation: continuation,
                        pendingToolCalls: &pendingToolCalls
                    )
                } else {
                    continuation.yield(.textDelta(text))
                }
            case let .toolCall(mlxCall):
                let halyardCall = MLXToolBridge.halyardToolCall(from: mlxCall)
                pendingToolCalls.append(halyardCall)
                continuation.yield(.toolCallStart(halyardCall))
                continuation.yield(.toolCallEnd(id: halyardCall.id))
            case let .info(info):
                continuation.yield(.usage(TokenUsage(
                    inputTokens: info.promptTokenCount,
                    outputTokens: info.generationTokenCount
                )))
            default:
                // mlx-swift-lm 3.33 added `.reasoning`, `.rejectedToolCall`
                // and `.steering`. Halyard has no provider event for reasoning
                // yet, and the library's own guidance is to record `.chunk`
                // alone as the reply, so these are dropped. `default` (not
                // the named cases) keeps this compiling on older 3.x too.
                break
            }
        }
    }

    // swiftlint:enable type_body_length

    extension Halyard.ContentPart {
        fileprivate var isImage: Bool {
            if case .image = self {
                true
            } else {
                false
            }
        }
    }
#endif
