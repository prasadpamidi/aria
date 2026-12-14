#if canImport(FoundationModels)
    import Aria
    import Foundation
    import FoundationModels

    // MARK: - throughPipeline

    /// `tool`, with every call it gets going through `pipeline` (G1).
    ///
    /// Applied by `FoundationModelsProvider` to every tool it gives a
    /// session, whoever built it: Aria's typed bridge, an app's MCP
    /// bridge, a workflow tool. The session calls tools and feeds their
    /// output back into generation itself, so this is the only place
    /// Aria's per-call safeguards can reach those calls: the timeout, a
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
        allowance: ToolResultAllowance? = nil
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
                descriptorHash: definition?.descriptorHash
            )
        }
        return wrap(tool)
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
            let invocation = await self.pipeline.invoke(
                call,
                allowance: self.allowance,
                progress: self.progress,
                effect: self.effect,
                descriptorHash: self.descriptorHash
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

#endif
