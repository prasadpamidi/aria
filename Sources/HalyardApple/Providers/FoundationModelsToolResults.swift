#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import Halyard

    // MARK: - throughPipeline

    /// `tool`, with every call it gets going through `pipeline` (G1).
    ///
    /// Applied by `FoundationModelsProvider` to every tool it gives a
    /// session, whoever built it: Halyard's typed bridge, an app's MCP
    /// bridge, a workflow tool. The session calls tools and feeds their
    /// output back into generation itself, so this is the only place
    /// Halyard's per-call safeguards can reach those calls: the timeout, a
    /// thrown error turned into a failed result the model reads, the
    /// result bound (S9/S13), and the runaway guard's call count.
    ///
    /// `definition` is the tool as the context selected it. Its
    /// description, when shorter than the tool's own, replaces it:
    /// `ContextAssembler` sends a `ToolCard` when the full definitions
    /// don't fit the tool share (S15), and the session tool has to say
    /// the same thing or the card saves nothing on device. Its effect
    /// (G3) and descriptor hash (G6) go to the gate.
    ///
    /// `progress` is marked as the session calls the tool and again as
    /// it returns: the model has finished the arguments, which is how
    /// `RunawayGuard` knows the turn is making progress (S15b). When the
    /// turn is out of tool calls the tool tells the model so instead of
    /// running.
    ///
    /// `allowance`, when given, bounds each result to what the
    /// attempt's earlier results left of the share instead of the whole
    /// share, so a turn that fetches several large results stays within
    /// one share (S13c). Give every tool of one attempt the same one.
    @available(iOS 26.0, macOS 26.0, *)
    func throughPipeline(
        _ tool: any FoundationModels.Tool,
        pipeline: ToolInvocationPipeline,
        definition: ToolDefinition? = nil,
        progress: RunawayGuard.Progress? = nil,
        allowance: ToolResultAllowance? = nil,
        binding: FoundationModelsToolBinding? = nil
    ) -> any FoundationModels.Tool {
        let shorter = definition.map(\.description).flatMap { $0.count < tool.description.count ? $0 : nil }
        func wrap(_ base: some FoundationModels.Tool) -> any FoundationModels.Tool {
            PipelinedTool(
                base: base,
                pipeline: pipeline,
                descriptionOverride: shorter,
                progress: progress,
                allowance: allowance,
                effect: definition?.effect,
                descriptorHash: definition?.descriptorHash,
                inputSchema: definition?.inputSchema,
                binding: binding
            )
        }
        return wrap(tool)
    }

    // MARK: - FoundationModelsToolBinding

    /// The request a session's tools serve (H2).
    ///
    /// A session's tools are built for one request: they send its events
    /// to its stream, run calls through its pipeline (bound to its run's
    /// ledger, gate and audit), and mark its progress and allowance. A
    /// kept session continued by a later request still holds those
    /// tools, so they read all of that from a binding the later request
    /// rebinds to itself.
    @available(iOS 26.0, macOS 26.0, *)
    final class FoundationModelsToolBinding: @unchecked Sendable {
        // MARK: Lifecycle

        init(send: @escaping @Sendable (ProviderEvent) -> Void) {
            self.state = Bound(send: send, pipeline: nil, progress: nil, allowance: nil)
        }

        // MARK: Internal

        struct Bound {
            var send: @Sendable (ProviderEvent) -> Void
            var pipeline: ToolInvocationPipeline?
            var progress: RunawayGuard.Progress?
            var allowance: ToolResultAllowance?
        }

        var current: Bound {
            self.lock.withLock { self.state }
        }

        func send(_ event: ProviderEvent) {
            self.current.send(event)
        }

        func bind(pipeline: ToolInvocationPipeline, progress: RunawayGuard.Progress, allowance: ToolResultAllowance) {
            self.lock.withLock {
                self.state.pipeline = pipeline
                self.state.progress = progress
                self.state.allowance = allowance
            }
        }

        /// Serve the request `other` was made for from now on.
        func rebind(to other: FoundationModelsToolBinding) {
            let bound = other.current
            self.lock.withLock { self.state = bound }
        }

        // MARK: Private

        private let lock = NSLock()
        private var state: Bound
    }

    // MARK: - PipelinedTool

    /// Forwards everything to `base` and runs each call through the
    /// pipeline.
    @available(iOS 26.0, macOS 26.0, *)
    struct PipelinedTool<Base: FoundationModels.Tool>: FoundationModels.Tool {
        // MARK: Internal

        typealias Arguments = Base.Arguments
        typealias Output = String

        let base: Base
        let pipeline: ToolInvocationPipeline
        var descriptionOverride: String?
        var progress: RunawayGuard.Progress?
        var allowance: ToolResultAllowance?
        /// What the tool changes, as the caller's definition declares it,
        /// for the run's gate (G3).
        var effect: ToolEffect?
        /// The definition's descriptor hash, which grants are bound to
        /// (G6).
        var descriptorHash: String?
        /// The definition's arguments, so a call that leaves out a
        /// required one does not run (G1e).
        var inputSchema: JSONSchema?
        /// When set, the request the session is serving now: its
        /// pipeline, progress and allowance replace the ones above, so a
        /// kept session's tools answer to the request continuing it (H2).
        var binding: FoundationModelsToolBinding?

        var name: String { self.base.name }
        var description: String { self.descriptionOverride ?? self.base.description }
        var parameters: GenerationSchema { self.base.parameters }
        var includesSchemaInInstructions: Bool { self.base.includesSchemaInInstructions }

        /// The output as the text the model would have read.
        static func text(of output: Base.Output) -> String {
            if let text = output as? String {
                return text
            }
            if let content = output as? GeneratedContent {
                return content.jsonString
            }
            return String(describing: output.promptRepresentation)
        }

        /// The arguments as JSON, for the call record. FoundationModels
        /// hands typed arguments; dynamic tools get `GeneratedContent`.
        static func json(of arguments: Base.Arguments) -> JSONValue {
            if let content = arguments as? GeneratedContent,
               let data = content.jsonString.data(using: .utf8),
               let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
                return value
            }
            if let encodable = arguments as? any Encodable, let value = try? encodeOpened(encodable) {
                return value
            }
            return .object([:])
        }

        func call(arguments: Base.Arguments) async throws -> String {
            let call = ToolCall(id: UUID().uuidString, name: self.name, arguments: Self.json(of: arguments))
            nonisolated(unsafe) let arguments = arguments
            let base = self.base
            let bound = self.binding?.current
            let invocation = await (bound?.pipeline ?? self.pipeline).invoke(
                call,
                allowance: bound?.allowance ?? self.allowance,
                progress: bound?.progress ?? self.progress,
                effect: self.effect,
                descriptorHash: self.descriptorHash,
                inputSchema: self.inputSchema
            ) {
                try await .text(Self.text(of: base.call(arguments: arguments)))
            }
            return invocation.text
        }

        // MARK: Private

        private static func encodeOpened(_ value: some Encodable) throws -> JSONValue {
            try JSONValue.encode(value)
        }
    }

    // MARK: - FoundationModelsToolResultReader

    /// `ReadToolResultTool` for FoundationModels, whose tool router
    /// needs a `@Generable` input.
    ///
    /// Register it like any typed tool:
    ///
    /// ```swift
    /// let reader = registerFoundationModelsTool(FoundationModelsToolResultReader())
    /// // reader.anyTool → AgentConfig.tools, reader.factory → typedTools
    /// ```
    ///
    /// Use the same store as the policies that digest results (both
    /// default to `InMemoryToolResultStore.shared`).
    @available(iOS 26.0, macOS 26.0, *)
    public struct FoundationModelsToolResultReader: GenerableTool {
        // MARK: Lifecycle

        public init(
            store: any ToolResultStore = InMemoryToolResultStore.shared,
            pageTokens: Int = 600
        ) {
            self.store = store
            self.pageTokens = max(1, pageTokens)
        }

        // MARK: Public

        @Generable
        public struct Input: Codable, Sendable {
            @Guide(description: "The saved result's id from the result's footer, such as result-1a2b3c.")
            public var id: String
            @Guide(description: "Character to start reading from, as the footer gives it.")
            public var offset: Int?
            @Guide(description: "Return only lines containing this text.")
            public var find: String?
        }

        public typealias Output = ReadToolResultTool.Output

        public static let name = ReadToolResultTool.name
        public static let description = ReadToolResultTool.description

        public static var inputSchema: JSONSchema {
            ReadToolResultTool.inputSchema
        }

        public func call(_ input: Input, context _: ToolContext) async throws -> Output {
            try await ReadToolResultTool.read(
                ReadToolResultTool.Input(id: input.id, offset: input.offset, find: input.find),
                store: self.store,
                pageTokens: self.pageTokens,
                tokenCounter: HeuristicTokenCounter(charactersPerTextToken: 3)
            )
        }

        // MARK: Private

        private let store: any ToolResultStore
        private let pageTokens: Int
    }

    // MARK: - FoundationModelsProvider + session tools

    @available(iOS 26.0, macOS 26.0, *)
    extension FoundationModelsProvider {
        /// The tools this request offers the session, built from
        /// `typedTools` and sending through `binding`.
        func offeredTools(
            _ executableTools: [AnyTool],
            honourSelection: Bool,
            progress: RunawayGuard.Progress,
            binding: FoundationModelsToolBinding
        ) -> [any FoundationModels.Tool] {
            // Build the typed FM tools. Each factory is invoked with a
            // closure that yields events into this stream's
            // continuation, so per-call `toolCallExecuted` events flow
            // back through the agent layer. FM's iOS 26.0 tool router
            // was found to resolve only compile-time `@Generable`
            // arguments (27.2 also fills run-time schemas, G1g), so the
            // tools themselves come from `typedTools` — but which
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
                factory { event in binding.send(event) }
            }
            let allTools = self.sessionTools(
                builtTools,
                selection: executableTools,
                progress: progress,
                binding: binding
            )
            // An empty selection means the caller expressed no
            // preference — the definition-only entry point supplies
            // none — so offer everything rather than nothing.
            if executableTools.isEmpty {
                return honourSelection ? [] : allTools
            }
            let selected = Set(executableTools.map(\.name))
            return allTools.filter { selected.contains($0.name) }
        }

        /// `tools` as the session gets them: each call through the
        /// shared `ToolInvocationPipeline` (timeout, failures as
        /// results, results bounded by the policy; G1), each
        /// description the assembler's when it sent a shorter one (a `ToolCard`, S15), and each call marking the
        /// attempt's progress for the runaway guard (S15b). The tools
        /// share one result allowance, so the results of one attempt
        /// fit the result share together (S13c).
        func sessionTools(
            _ tools: [any FoundationModels.Tool],
            selection: [AnyTool],
            progress: RunawayGuard.Progress,
            binding: FoundationModelsToolBinding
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
            binding.bind(pipeline: pipeline, progress: progress, allowance: allowance)
            return tools.map { tool in
                throughPipeline(
                    tool,
                    pipeline: pipeline,
                    definition: definitions[tool.name],
                    progress: progress,
                    allowance: allowance,
                    binding: binding
                )
            }
        }
    }

#endif
