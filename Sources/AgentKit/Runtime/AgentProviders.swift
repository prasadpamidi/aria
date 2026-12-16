import Foundation
import Halyard

#if canImport(FoundationModels)
    import FoundationModels
    import HalyardApple

    // MARK: - Injected closures

    /// Supplies the host's app-specific tools (MCP / workflow / plugin /
    /// skill-load) for an agent, as `FoundationModelsToolKit`s.
    @available(iOS 26.0, macOS 26.0, *)
    public typealias AgentExtraToolsProvider = @MainActor @Sendable (AgentDefinition) -> [FoundationModelsToolKit]

    /// Supplies the host's app-specific middleware chain extensions per
    /// agent definition. Returned middlewares are inserted between
    /// `HistoryMiddleware` and `HistoryWindowMiddleware` (i.e. after the
    /// thread is loaded, before the hard window cap engages). This is
    /// where summarization must sit so it sees the full loaded history
    /// before turns get dropped; RAG and fact-extraction don't care about
    /// position (their hooks are time-based, not state-pipeline-based)
    /// but happen to live in the same slot for symmetry. Return `[]`
    /// (the default) for no extras.
    @available(iOS 26.0, macOS 26.0, *)
    public typealias AgentExtraMiddlewareProvider = @MainActor @Sendable (AgentDefinition) -> [any AgentMiddleware]

    /// Supplies the `ToolGate` an agent run's tool calls answer to
    /// (G4), or `nil` for none. `attended` is whether the user started
    /// the run and is likely watching: a host can ask on a card when
    /// they are, and through a notification or a stricter mode when
    /// they are not.
    @available(iOS 26.0, macOS 26.0, *)
    public typealias AgentToolGateProvider = @MainActor @Sendable (AgentDefinition, _ attended: Bool) -> ToolGate?

    /// Supplies the host's LLM routing for an agent run.
    @available(iOS 26.0, macOS 26.0, *)
    public typealias AgentProviderFactory = @MainActor @Sendable (
        _ definition: AgentDefinition,
        _ typedFactories: [FoundationModelsToolFactory],
        _ instructions: String
    ) -> any LLMProvider

    // MARK: - AgentProviders

    /// Ready-made provider factories for `AgentRuntime.boot(makeProvider:)`.
    /// Consumers that only need the default on-device model can pass
    /// `AgentProviders.foundationModelsOnly`; apps with server / MLX
    /// routing supply their own closure instead.
    @available(iOS 26.0, macOS 26.0, *)
    public enum AgentProviders {
        @MainActor
        public static func foundationModelsOnly(
            _: AgentDefinition,
            _ typedFactories: [FoundationModelsToolFactory],
            _: String
        ) -> any LLMProvider {
            FoundationModelsProvider(typedTools: typedFactories)
        }
    }

#endif
