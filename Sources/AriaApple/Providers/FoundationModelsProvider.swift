#if canImport(FoundationModels)
    import Aria
    import Foundation
    import FoundationModels
    import os

    private let fmLog = Logger(subsystem: "com.aria.apple", category: "foundationmodels")

    // MARK: - FoundationModelsProvider

    /// An `LLMProvider` backed by Apple's on-device `FoundationModels`.
    ///
    /// Requires iOS 26 / macOS 26 / iPadOS 26 / visionOS 26 at runtime. The
    /// surrounding module compiles on earlier OS versions but instances of
    /// this type cannot be constructed there — `@available` enforces that.
    ///
    /// History is handed to the model as a `FoundationModels.Transcript`:
    /// system prompts become `Instructions`, prior user turns become
    /// `prompt` entries, prior assistant text becomes `response` entries,
    /// prior tool calls become `toolCalls` entries, and prior tool
    /// results become `toolOutput` entries. On iOS 27, in-memory JPEG and
    /// PNG content becomes an image attachment when the selected model
    /// declares vision support. Only the *last* message in the input array
    /// is sent as the new prompt to `streamResponse(to:)`.
    /// This avoids the transcript-style hallucination the model produces
    /// when given concatenated `User: …\nAssistant: …` text.
    @available(iOS 26.0, macOS 26.0, *)
    public struct FoundationModelsProvider: LLMProvider {
        // MARK: Lifecycle

        public init(
            defaultInstructions: String? = nil,
            capabilities: ProviderCapabilities = .foundationModelsDefault,
            typedTools: [FoundationModelsToolFactory] = [],
            profileConfiguration: FoundationModelsProfileConfiguration? = nil,
            toolResultPolicy: ToolResultPolicy? = nil,
            runawayGuard: RunawayGuard = RunawayGuard(),
            toolTimeout: Duration = .seconds(60),
            onToolInvocation: (@Sendable (ToolInvocation) -> Void)? = nil
        ) {
            self.init(
                defaultInstructions: defaultInstructions,
                capabilities: capabilities,
                typedTools: typedTools,
                profileConfiguration: profileConfiguration,
                toolResultPolicy: toolResultPolicy,
                runawayGuard: runawayGuard,
                toolTimeout: toolTimeout,
                onToolInvocation: onToolInvocation,
                sessionFactory: .systemDefault
            )
        }

        #if compiler(>=6.4)
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            @available(tvOS, unavailable)
            public init(
                model: some LanguageModel,
                defaultInstructions: String? = nil,
                capabilities: ProviderCapabilities,
                typedTools: [FoundationModelsToolFactory] = [],
                profileConfiguration: FoundationModelsProfileConfiguration? = nil,
                toolResultPolicy: ToolResultPolicy? = nil,
                runawayGuard: RunawayGuard = RunawayGuard(),
                toolTimeout: Duration = .seconds(60),
                onToolInvocation: (@Sendable (ToolInvocation) -> Void)? = nil
            ) {
                self.init(
                    defaultInstructions: defaultInstructions,
                    capabilities: capabilities,
                    typedTools: typedTools,
                    profileConfiguration: profileConfiguration,
                    toolResultPolicy: toolResultPolicy,
                    runawayGuard: runawayGuard,
                    toolTimeout: toolTimeout,
                    onToolInvocation: onToolInvocation,
                    sessionFactory: .injected(
                        model: model,
                        declaredCapabilities: capabilities
                    )
                )
            }
        #endif

        init(
            defaultInstructions: String? = nil,
            capabilities: ProviderCapabilities = .foundationModelsDefault,
            typedTools: [FoundationModelsToolFactory] = [],
            profileConfiguration: FoundationModelsProfileConfiguration? = nil,
            toolResultPolicy: ToolResultPolicy? = nil,
            runawayGuard: RunawayGuard = RunawayGuard(),
            toolTimeout: Duration = .seconds(60),
            onToolInvocation: (@Sendable (ToolInvocation) -> Void)? = nil,
            sessionFactory: FoundationModelsSessionFactory
        ) {
            self.runawayGuard = runawayGuard
            self.toolTimeout = toolTimeout
            self.onToolInvocation = onToolInvocation
            self.defaultInstructions = defaultInstructions
            self.capabilities = capabilities
            self.typedTools = typedTools
            self.profileConfiguration = profileConfiguration
            self.toolResultPolicy = toolResultPolicy ?? Self.defaultToolResultPolicy(for: capabilities)
            self.sessionFactory = sessionFactory
        }

        // MARK: Public

        /// Most tokens one reply may generate, unless the caller's
        /// `GenerationOptions.maxTokens` says otherwise (S15).
        ///
        /// The 4,096-token window holds the reply as well as the input,
        /// and the session refuses, rather than truncates, a reply that
        /// runs past it. On the Mac, "List my Outlook messages from
        /// today" with six tools offered made no tool call and generated
        /// for 78 s until the session failed at 4,099 tokens, from a
        /// 678-token start. The same failure was first read as tool
        /// schemas filling the window. The budget Avyra and this
        /// provider assume holds back 768 tokens for the reply; capping
        /// generation there turns a runaway reply into a long answer
        /// instead of a lost turn.
        public static let defaultMaximumResponseTokens = 768

        public let capabilities: ProviderCapabilities

        /// Where sessions are kept between requests so a request that
        /// only adds to the last one continues it (H2). `nil` builds a
        /// session for every request. Pass one cache to every provider
        /// built for the same conversation, or keep the provider.
        public var sessionCache: FoundationModelsSessionCache? = FoundationModelsSessionCache()

        public func stream(
            messages: [Message],
            tools _: [ToolDefinition],
            options: Aria.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            // No `AnyTool`s available on this overload — the agent layer
            // calls `stream(messages:executableTools:options:)` instead
            // when tools should be executed. This path has no selection
            // to honour, so every registered tool is offered.
            self.streamCore(
                messages: messages,
                executableTools: [],
                honourSelection: false,
                options: options
            )
        }

        public func stream(
            messages: [Message],
            executableTools: [AnyTool],
            options: Aria.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            // A selection arrived, so an empty one means *none* — not
            // "no preference". Conflating the two let a deliberate
            // "send no tools" decision reach the model as "send all
            // twelve": `DefaultContextAssembler(unrankedFillLimit: 0)`
            // selected nothing for a statement needing no tool, and the
            // request went out at 4,091 tokens against a 4,096 ceiling
            // and was refused. Two features written a week apart, each
            // correct alone.
            self.streamCore(
                messages: messages,
                executableTools: executableTools,
                honourSelection: true,
                options: options
            )
        }

        // MARK: Internal

        struct PreparedInput {
            let prompt: Prompt
            let transcript: Transcript
            let requiresVision: Bool
        }

        static let maximumToolNameLength = 64

        // Read by extensions in sibling files (e.g.
        // `FoundationModelsStructured.swift`).
        let defaultInstructions: String?
        let typedTools: [FoundationModelsToolFactory]
        let profileConfiguration: FoundationModelsProfileConfiguration?
        let sessionFactory: FoundationModelsSessionFactory

        /// Bounds what a tool returns before this provider's session
        /// hands it to the model.
        ///
        /// FoundationModels calls tools inside its own session and
        /// feeds the output straight back into generation, so no agent
        /// middleware or assembler ever sees it. A 50 KB MCP result went
        /// to a 4,096-token model whole and failed every time (stress
        /// S13). Every tool the session is given is wrapped so its
        /// output goes through this policy first.
        ///
        /// `nil` at init derives one from the same budget shape Avyra
        /// uses for this model (768 tokens held for the reply), which
        /// matches what `Agent` derives for its history, so the model
        /// reads the same digest now that history keeps for later.
        /// Pass `.unbounded` to hand results over whole.
        let toolResultPolicy: ToolResultPolicy

        /// Keeps a runaway turn from costing the turn (S15b).
        ///
        /// About one tool turn in six to twenty on the Mac generated for
        /// 70–90 s and then failed at 4,096 tokens from a start under
        /// 700, with the reply cap set: sometimes silently, more often
        /// after calling a tool (then stalling, or calling tools again
        /// and again). Every session tool marks progress as it is
        /// called and refuses to run past `maxToolCalls`; see
        /// `RunawayGuard` for what happens to each shape. `.off` turns
        /// it off.
        let runawayGuard: RunawayGuard

        /// How long one session tool call may run before it ends as a
        /// failed result the model reads (G1). The session runs tools
        /// itself, so without it a hung server held the turn.
        let toolTimeout: Duration

        /// Told about every tool call the session runs, once it ends.
        let onToolInvocation: (@Sendable (ToolInvocation) -> Void)?

        static func maximumResponseTokens(for options: Aria.GenerationOptions) -> Int {
            max(1, options.maxTokens ?? self.defaultMaximumResponseTokens)
        }

        static func defaultToolResultPolicy(for capabilities: ProviderCapabilities) -> ToolResultPolicy {
            ToolResultPolicy(budget: ContextBudget(
                total: capabilities.effectiveContextTokens ?? 4096,
                reservedForOutput: 768
            ))
        }

        /// Pull the new-turn prompt out of the message list. Returns the
        /// text that should be sent via `streamResponse(to:)` plus the
        /// remaining history that becomes the `Transcript`.
        ///
        /// Throws when there is no usable message at the end. The agent
        /// loop always passes the latest user message last, so the `.user`
        /// branch is the production path; the trailing-`.tool`/.assistant
        /// branches keep the helper composable for direct provider use.
        static func extractPrompt(
            from messages: [Message]
        ) throws -> (prompt: String, history: [Message]) {
            guard let last = messages.last else {
                throw AgentError.configurationInvalid(
                    "FoundationModelsProvider needs at least one message"
                )
            }
            guard !last.textContent.isEmpty else {
                throw AgentError.configurationInvalid(
                    "Last message must carry text to seed the next response"
                )
            }
            return (last.textContent, Array(messages.dropLast()))
        }

        static func extractPromptMessage(
            from messages: [Message]
        ) throws -> (prompt: Message, history: [Message]) {
            guard let last = messages.last else {
                throw AgentError.configurationInvalid(
                    "FoundationModelsProvider needs at least one message"
                )
            }
            let hasPromptContent = last.content.contains { part in
                switch part {
                case .text, .image:
                    true
                case .audio, .toolUse, .toolResult:
                    false
                }
            }
            guard hasPromptContent else {
                throw AgentError.configurationInvalid(
                    "Last message must carry text or an image to seed the next response"
                )
            }
            return (last, Array(messages.dropLast()))
        }

        static func containsImage(in content: [ContentPart]) -> Bool {
            content.contains { part in
                if case .image = part {
                    true
                } else {
                    false
                }
            }
        }

        static func prepareInput(
            messages: [Message],
            defaultInstructions: String?,
            toolDefinitions: [Transcript.ToolDefinition],
            supportsVision: Bool
        ) throws -> PreparedInput {
            let hasImages = messages.contains { self.containsImage(in: $0.content) }
            guard hasImages else {
                let extracted = try self.extractPrompt(from: messages)
                return PreparedInput(
                    prompt: Prompt(extracted.prompt),
                    transcript: self.buildTranscript(
                        history: extracted.history,
                        defaultInstructions: defaultInstructions,
                        toolDefinitions: toolDefinitions
                    ),
                    requiresVision: false
                )
            }

            #if compiler(>=6.4)
                guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
                    throw AgentError.providerRejected(.init(
                        kind: .unsupportedCapability,
                        message: "Foundation Models image input requires iOS 27 or macOS 27"
                    ))
                }
                let extracted = try self.extractPromptMessage(from: messages)
                let promptParts = try FoundationModelsImageBridge.resolve(
                    extracted.prompt.content,
                    supportsVision: supportsVision
                )
                return try PreparedInput(
                    prompt: FoundationModelsImageBridge.prompt(from: promptParts),
                    transcript: self.buildMultimodalTranscript(
                        history: extracted.history,
                        defaultInstructions: defaultInstructions,
                        toolDefinitions: toolDefinitions,
                        supportsVision: supportsVision
                    ),
                    requiresVision: true
                )
            #else
                throw AgentError.providerRejected(.init(
                    kind: .unsupportedCapability,
                    message: "Foundation Models image input requires the iOS 27 SDK"
                ))
            #endif
        }

        /// Convert prior `Message` history into a `Transcript`. System
        /// messages collapse into a single `Instructions` entry (along
        /// with the configured default instructions and the bridge tool
        /// definitions). Other roles map to their corresponding entry
        /// type one-for-one.
        static func buildTranscript(
            history: [Message],
            defaultInstructions: String?,
            toolDefinitions: [Transcript.ToolDefinition]
        ) -> Transcript {
            var entries: [Transcript.Entry] = []
            if let instructions = self.makeInstructions(
                history: history,
                defaultInstructions: defaultInstructions,
                toolDefinitions: toolDefinitions
            ) {
                entries.append(.instructions(instructions))
            }

            let toolNameByCallId = Self.toolNameMap(in: history)
            for message in history where message.role != .system {
                entries.append(contentsOf: self.entries(for: message, toolNames: toolNameByCallId))
            }
            return Transcript(entries: entries)
        }

        /// Partition tools into those FoundationModels will accept and
        /// human-readable reasons for the rest.
        ///
        /// Deliberately conservative about names: identifiers that are
        /// ASCII letters, digits and underscores are what every
        /// provider agrees on, and a runtime-named tool has no author
        /// to catch a bad one at compile time.
        static func registrable(
            _ tools: [any FoundationModels.Tool]
        ) -> (accepted: [any FoundationModels.Tool], rejected: [String]) {
            var accepted: [any FoundationModels.Tool] = []
            var rejected: [String] = []
            var seen: Set<String> = []
            for tool in tools {
                let name = tool.name
                if name.isEmpty {
                    rejected.append("(empty name)")
                    continue
                }
                if name.count > Self.maximumToolNameLength {
                    rejected.append("\(name.prefix(40))… — name is \(name.count) characters")
                    continue
                }
                let valid = name.allSatisfy { character in
                    character.isASCII && (character.isLetter || character.isNumber || character == "_")
                }
                if !valid {
                    rejected.append("\(name) — name has characters outside [A-Za-z0-9_]")
                    continue
                }
                if !seen.insert(name).inserted {
                    rejected.append("\(name) — duplicate name")
                    continue
                }
                accepted.append(tool)
            }
            return (accepted, rejected)
        }

        static func checkAvailability() throws {
            let availability = SystemLanguageModel.default.availability
            switch availability {
            case .available:
                return
            case let .unavailable(reason):
                throw FoundationModelsErrorMapper.mapUnavailable(reason)
            @unknown default:
                throw AgentError.providerRejected(.init(
                    kind: .providerUnavailable,
                    message: "Foundation Models availability is unknown"
                ))
            }
        }

        // MARK: Fileprivate

        // Transcript construction helpers live in
        // FoundationModelsTranscript.swift to keep this type body small.

        fileprivate func runHandlingErrors(
            messages: [Message],
            executableTools: [AnyTool],
            honourSelection: Bool,
            reply: ReplyShape,
            progress: RunawayGuard.Progress,
            continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
        ) async {
            do {
                try await self.run(
                    messages: messages,
                    executableTools: executableTools,
                    honourSelection: honourSelection,
                    reply: reply,
                    progress: progress,
                    continuation: continuation
                )
            } catch {
                continuation.finish(throwing: FoundationModelsErrorMapper.map(error))
            }
        }

        // MARK: Private

        /// `tools` as the session gets them: each call through the
        /// shared `ToolInvocationPipeline` (timeout, failures as
        /// results, results bounded by the policy; G1), each
        /// description the assembler's when it sent a shorter one (a `ToolCard`, S15), and each call marking the
        /// attempt's progress for the runaway guard (S15b). The tools
        /// share one result allowance, so the results of one attempt
        /// fit the result share together (S13c).
        private func sessionTools(
            _ tools: [any FoundationModels.Tool],
            selection: [AnyTool],
            progress: RunawayGuard.Progress
        ) -> [any FoundationModels.Tool] {
            let readerAvailable = tools.contains { $0.name == ReadToolResultTool.name }
            // The definitions as selected (cards included): their
            // descriptions, effects (G3) and descriptor hashes (G6).
            let definitions = Dictionary(
                selection.map { ($0.name, $0.definition) },
                uniquingKeysWith: { first, _ in first }
            )
            let allowance = ToolResultAllowance(policy: self.toolResultPolicy)
            let pipeline = ToolInvocationPipeline(
                timeout: self.toolTimeout,
                resultPolicy: self.toolResultPolicy,
                readerAvailable: readerAvailable,
                onInvocation: self.onToolInvocation
            )
            return tools.map { tool in
                throughPipeline(
                    tool,
                    pipeline: pipeline,
                    definition: definitions[tool.name],
                    progress: progress,
                    allowance: allowance
                )
            }
        }

        private func run(
            messages: [Message],
            executableTools: [AnyTool],
            honourSelection: Bool,
            reply: ReplyShape,
            progress: RunawayGuard.Progress,
            continuation: AsyncThrowingStream<ProviderEvent, any Error>.Continuation
        ) async throws {
            // Build the typed FM tools. Each factory is invoked with a
            // closure that yields events into this stream's
            // continuation, so per-call `toolCallExecuted` events flow
            // back through the agent layer. FM's iOS 26 tool router
            // only resolves compile-time `@Generable` arguments, so the
            // tools themselves must come from `typedTools` — but which
            // of them to offer is the caller's decision.
            //
            // `executableTools` used to be ignored entirely, so every
            // tool registered at construction reached the session on
            // every turn no matter what the caller selected. With a
            // large tool surface that silently overflows the model's
            // 4,096-token window: an agent that had narrowed 27 tools
            // to 8 still sent all 27, and the request was refused at
            // 6,042 tokens.
            let builtTools: [any FoundationModels.Tool] = self.typedTools.map { factory in
                factory { event in continuation.yield(event) }
            }
            let allTools = self.sessionTools(builtTools, selection: executableTools, progress: progress)
            // An empty selection means the caller expressed no
            // preference — the definition-only entry point supplies
            // none — so offer everything rather than nothing.
            let fmTools: [any FoundationModels.Tool]
            if executableTools.isEmpty {
                fmTools = honourSelection ? [] : allTools
            } else {
                let selected = Set(executableTools.map(\.name))
                fmTools = allTools.filter { selected.contains($0.name) }
            }
            // Drop tools FoundationModels cannot register, rather than
            // letting one of them take the turn down.
            //
            // `LanguageModelSession(tools:)` fails as a whole if any
            // tool is malformed — duplicate names above all — and the
            // failure surfaces as an opaque `tokengeneration Code=10`
            // during prefill, with no tokens, no tool calls, and
            // nothing naming the offender. Runtime-named tools make
            // that reachable: workflow tools derive their name by
            // snake-casing a user-entered title, so two workflows
            // called "Morning Brief" and "morning brief!" collide, and
            // a title with an accent produces a non-ASCII identifier.
            //
            // A dropped tool costs one capability for one turn. An
            // unregistrable session costs the turn, and gives nobody a
            // way to find out why.
            let (registrableTools, rejected) = Self.registrable(fmTools)
            for reason in rejected {
                fmLog.error("tool not offered to FoundationModels: \(reason, privacy: .public)")
            }
            let toolDefinitions = registrableTools.map { Transcript.ToolDefinition(tool: $0) }
            let input = try Self.prepareInput(
                messages: messages,
                defaultInstructions: self.defaultInstructions,
                toolDefinitions: toolDefinitions,
                supportsVision: self.capabilities.supportsVision
            )
            var requirements: FoundationModelsSessionRequirements = []
            if !registrableTools.isEmpty {
                requirements.insert(.toolCalling)
            }
            if input.requiresVision {
                requirements.insert(.vision)
            }
            // A session's tools are bound to this request, so only a
            // request offering none continues a kept one (H2).
            let keeps = registrableTools.isEmpty && !input.requiresVision ? self.sessionCache : nil
            let session = try self.session(
                continuingFrom: keeps,
                tools: registrableTools,
                transcript: input.transcript,
                requirements: requirements
            )

            let messageId = UUID().uuidString
            continuation.yield(.messageStart(messageId: messageId))

            var emittedCount = 0
            let stream = self.responseStream(session, to: input.prompt, reply: reply)
            for try await snapshot in stream {
                try Task.checkCancellation()
                // Extract the cumulative text synchronously inside the loop
                // body so the non-Sendable `Snapshot` never crosses an
                // await boundary.
                let cumulative = String(describing: snapshot.content)
                guard cumulative.count > emittedCount else {
                    continue
                }
                let startIndex = cumulative.index(cumulative.startIndex, offsetBy: emittedCount)
                let delta = String(cumulative[startIndex...])
                continuation.yield(.textDelta(delta))
                emittedCount = cumulative.count
            }

            // What the request really cost, in the model's tokens, so
            // the agent can calibrate its estimate (A1).
            if let usage = await self.usage(of: session) {
                continuation.yield(.usage(usage))
            }
            self.keep(session, in: keeps, requirements: requirements)
            continuation.yield(.messageStop(.endTurn))
            continuation.finish()
        }
    }

    // MARK: - Usage (A1) and reasoning (A2)

    @available(iOS 26.0, macOS 26.0, *)
    extension FoundationModelsProvider {
        /// How long the reply may run, and how much the model thinks
        /// first where it reasons (A2).
        struct ReplyShape: Sendable {
            let maximumTokens: Int
            let reasoningLevel: Aria.ReasoningLevel?
        }

        /// What the request cost: counted by the system model's own
        /// tokenizer for the system model, and read from the session for
        /// any other model (Private Cloud Compute, Core AI; A2), whose
        /// tokens the system tokenizer doesn't count.
        func usage(of session: LanguageModelSession) async -> TokenUsage? {
            if self.sessionFactory.countsWithSystemModel {
                guard #available(iOS 26.4, macOS 26.4, *) else {
                    return nil
                }
                return await Self.usage(of: session.transcript)
            }
            #if compiler(>=6.4)
                if #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) {
                    return Self.sessionUsage(session)
                }
            #endif
            return nil
        }

        /// The session's reply to `prompt`, with `reasoningLevel` where
        /// the model reasons (A2).
        func responseStream(
            _ session: LanguageModelSession,
            to prompt: Prompt,
            reply: ReplyShape
        ) -> LanguageModelSession.ResponseStream<String> {
            let options = FoundationModels.GenerationOptions(maximumResponseTokens: reply.maximumTokens)
            #if compiler(>=6.4)
                if #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *),
                   let reasoningLevel = reply.reasoningLevel,
                   self.sessionFactory.supportsReasoning {
                    return session.streamResponse(
                        to: prompt,
                        options: options,
                        contextOptions: ContextOptions(reasoningLevel: Self.contextLevel(reasoningLevel))
                    )
                }
            #endif
            return session.streamResponse(to: prompt, options: options)
        }

        #if compiler(>=6.4)
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            static func contextLevel(_ level: Aria.ReasoningLevel) -> ContextOptions.ReasoningLevel {
                switch level {
                case .light: .light
                case .moderate: .moderate
                case .deep: .deep
                case let .custom(name): .custom(name)
                }
            }

            /// The session's own usage, for a request that ran no tools: a
            /// session that ran tools sent several requests, and their sum
            /// isn't what the assembler priced (A1).
            @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
            static func sessionUsage(_ session: LanguageModelSession) -> TokenUsage? {
                let entries = Array(session.transcript)
                let prompt = entries.lastIndex { entry in
                    if case .prompt = entry {
                        return true
                    }
                    return false
                } ?? 0
                let ranTools = entries[prompt...].contains { entry in
                    if case .toolCalls = entry {
                        return true
                    }
                    return false
                }
                guard !ranTools else {
                    return nil
                }
                let usage = session.usage
                return TokenUsage(inputTokens: usage.input.totalTokenCount, outputTokens: usage.output.totalTokenCount)
            }
        #endif
    }

    @available(iOS 26.4, macOS 26.4, *)
    extension FoundationModelsProvider {
        /// The request's tokens (everything up to and including the
        /// prompt) and the reply's (the response entries after it),
        /// counted by the model's own tokenizer. Tool calls and results
        /// the session ran in between count as neither, so a turn's
        /// reply budget (D1) is not spent by a tool result. `nil` when
        /// the transcript has no prompt or the count fails.
        static func usage(of transcript: Transcript) async -> TokenUsage? {
            let entries = Array(transcript)
            let isPrompt: (Transcript.Entry) -> Bool = { entry in
                if case .prompt = entry {
                    return true
                }
                return false
            }
            guard let prompt = entries.lastIndex(where: isPrompt) else {
                return nil
            }
            let responses = entries[(prompt + 1)...].filter { entry in
                if case .response = entry {
                    return true
                }
                return false
            }
            let model = SystemLanguageModel.default
            do {
                let input = try await model.tokenCount(for: Transcript(entries: Array(entries[...prompt])))
                let output = responses.isEmpty ? 0 : try await model.tokenCount(for: Transcript(entries: responses))
                return TokenUsage(inputTokens: input, outputTokens: output)
            } catch {
                return nil
            }
        }
    }

    // MARK: - Runaway guard

    @available(iOS 26.0, macOS 26.0, *)
    extension FoundationModelsProvider {
        /// Every request goes through `runawayGuard` (S15b): an attempt
        /// with no text and no tool call by the silence limit, or that
        /// overflows first, is sent again, then sent with no tools; one
        /// that stalls, loops or overflows after its tools ran is
        /// answered from their results with no tools offered.
        func streamCore(
            messages: [Message],
            executableTools: [AnyTool],
            honourSelection: Bool,
            options: Aria.GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            let maximumResponseTokens = Self.maximumResponseTokens(for: options)
            let offersTools = executableTools.isEmpty ? !honourSelection && !self.typedTools.isEmpty : true
            return self.runawayGuard.stream(
                offersTools: offersTools,
                onRetry: { Self.logRetry($0) },
                attempt: { attempt, progress in
                    let withoutTools = !attempt.offersTools
                    let sent = RunawayGuard.messages(messages, for: attempt)
                    return AsyncThrowingStream { continuation in
                        let task = Task {
                            await self.runHandlingErrors(
                                messages: sent,
                                executableTools: withoutTools ? [] : executableTools,
                                honourSelection: withoutTools || honourSelection,
                                reply: ReplyShape(
                                    maximumTokens: maximumResponseTokens,
                                    reasoningLevel: options.reasoningLevel
                                ),
                                progress: progress,
                                continuation: continuation
                            )
                        }
                        continuation.onTermination = { _ in task.cancel() }
                    }
                }
            )
        }

        private static func logRetry(_ retry: RunawayGuard.Retry) {
            let how = retry.reason.rawValue
            let next = String(describing: retry.next)
            fmLog.error("runaway turn (\(how, privacy: .public)); next \(next, privacy: .public)")
        }
    }

    // MARK: - Capabilities

    @available(iOS 26.0, macOS 26.0, *)
    extension ProviderCapabilities {
        /// Default capabilities for `FoundationModelsProvider`.
        /// Tool support resolves inside the model session via the
        /// typed-bridge adapter; the provider emits
        /// `ProviderEvent.toolCallExecuted` once each tool returns so the
        /// agent layer surfaces equivalent events to consumers.
        ///
        /// The window is the model's own `contextSize` where the OS
        /// reports it (iOS / macOS 26.4), so a budget derived from these
        /// capabilities follows the model rather than assuming 4,096
        /// (A1); 4,096 before that.
        public static var foundationModelsDefault: ProviderCapabilities {
            var window = 4096
            if #available(iOS 26.4, macOS 26.4, *) {
                window = SystemLanguageModel.default.contextSize
            }
            return .foundationModels(window: window)
        }

        static func foundationModels(window: Int) -> ProviderCapabilities {
            ProviderCapabilities(
                modelIdentifier: "apple.foundationmodels.default",
                supportsStreaming: true,
                supportsToolUse: true,
                supportsParallelToolCalls: false,
                supportsVision: false,
                supportsAudio: false,
                supportsStructuredOutput: true,
                supportsSystemPrompt: true,
                // The on-device model enforces a hard 4,096-token ceiling
                // across prompt *and* completion, and rejects the request
                // with `exceededContextWindowSize` rather than truncating.
                //
                // Reporting `nil` left callers nothing to budget against,
                // so they fell back to an optimistic default. That
                // produced exactly this failure in the field: a request
                // assembled against an assumed 8,192 and refused at 4,090
                // of 4,096.
                maxContextTokens: window,
                usableContextTokens: window
            )
        }
    }

#endif
