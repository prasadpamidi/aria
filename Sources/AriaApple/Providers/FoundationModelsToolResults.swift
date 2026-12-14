#if canImport(FoundationModels)
    import Aria
    import Foundation
    import FoundationModels

    // MARK: - boundingResults

    /// `tool`, with its output passed through `policy` before the
    /// session hands it to the model.
    ///
    /// Applied by `FoundationModelsProvider` to every tool it gives a
    /// session, whoever built it: Aria's typed bridge, an app's MCP
    /// bridge, a workflow tool. That is the only place a bound can
    /// reach a FoundationModels-run tool, since the session feeds the
    /// output back into generation itself.
    ///
    /// `description`, when given and shorter than the tool's own,
    /// replaces it: `ContextAssembler` sends a `ToolCard` when the full
    /// definitions don't fit the tool share (S15), and the session tool
    /// has to say the same thing or the card saves nothing on device.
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
    func boundingResults(
        of tool: any FoundationModels.Tool,
        policy: ToolResultPolicy,
        readerAvailable: Bool,
        description: String? = nil,
        progress: RunawayGuard.Progress? = nil,
        allowance: ToolResultAllowance? = nil
    ) -> any FoundationModels.Tool {
        let shorter = description.flatMap { $0.count < tool.description.count ? $0 : nil }
        let bounds = policy.maxTokens < .max && tool.name != ReadToolResultTool.name
        guard bounds || shorter != nil || progress != nil else {
            return tool
        }
        func wrap(_ base: some FoundationModels.Tool) -> any FoundationModels.Tool {
            ResultBoundingTool(
                base: base,
                policy: bounds ? policy : .unbounded,
                readerAvailable: readerAvailable,
                descriptionOverride: shorter,
                progress: progress,
                allowance: bounds ? allowance : nil
            )
        }
        return wrap(tool)
    }

    // MARK: - ResultBoundingTool

    /// Forwards everything to `base` and bounds what it returns.
    @available(iOS 26.0, macOS 26.0, *)
    struct ResultBoundingTool<Base: FoundationModels.Tool>: FoundationModels.Tool {
        typealias Arguments = Base.Arguments
        typealias Output = String

        let base: Base
        let policy: ToolResultPolicy
        let readerAvailable: Bool
        var descriptionOverride: String?
        var progress: RunawayGuard.Progress?
        var allowance: ToolResultAllowance?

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

        func call(arguments: Base.Arguments) async throws -> String {
            if let progress = self.progress {
                guard progress.mark() else {
                    return RunawayGuard.toolCallLimitMessage
                }
            }
            defer { self.progress?.markFinished() }
            let output = try await self.base.call(arguments: arguments)
            if let allowance = self.allowance {
                return await allowance.bound(
                    Self.text(of: output),
                    toolName: self.name,
                    readerAvailable: self.readerAvailable
                )
            }
            return await self.policy.bound(
                Self.text(of: output),
                toolName: self.name,
                readerAvailable: self.readerAvailable
            )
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
