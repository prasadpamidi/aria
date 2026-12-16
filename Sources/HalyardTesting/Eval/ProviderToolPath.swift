import Foundation
import Halyard

// MARK: - ProviderToolPath

/// How a model that runs its own tools, as FoundationModels does,
/// executes one of them in an eval.
///
/// The scripted model reports each call as already executed; this is
/// the part of the provider that actually runs the tool, so a slow or
/// failing tool behaves the way it would on device.
public enum ProviderToolPath: Sendable {
    /// The tool is called as it is, the way FoundationModels ran tools
    /// before the shared pipeline (G1): no timeout, and a thrown error
    /// ends the model's response, so the turn fails.
    case direct
    /// Through `ToolInvocationPipeline`, as `FoundationModelsProvider`
    /// runs every session tool since G1: the call times out, a thrown
    /// error becomes a failed result the model reads, and the turn
    /// goes on.
    case pipeline
}

// MARK: - ProviderRunsToolsModel

/// Wraps a scripted model whose turns report tools as already
/// executed, and runs each reported call for real through `path`.
final class ProviderRunsToolsModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(
        _ base: any LLMProvider,
        tools: [AnyTool],
        path: ProviderToolPath,
        toolTimeout: Duration,
        onInvocation: (@Sendable (ToolInvocation) -> Void)? = nil
    ) {
        self.base = base
        self.tools = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        self.path = path
        self.toolTimeout = toolTimeout
        self.onInvocation = onInvocation
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let scene = self.base.stream(messages: messages, tools: tools, options: options)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in scene {
                        if case let .toolCallExecuted(call, _) = event {
                            let result = try await self.run(call)
                            continuation.yield(.toolCallExecuted(call: call, result: result))
                        } else {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private let base: any LLMProvider
    private let tools: [String: AnyTool]
    private let path: ProviderToolPath
    private let toolTimeout: Duration
    private let onInvocation: (@Sendable (ToolInvocation) -> Void)?

    private func run(_ call: ToolCall) async throws -> ToolExecutionResult {
        guard let tool = self.tools[call.name] else {
            return ToolExecutionResult(output: .object(["error": .string("No tool named \(call.name)")]), isError: true)
        }
        switch self.path {
        case .direct:
            let started = ContinuousClock.now
            let output = try await tool.invoke(call.arguments, ToolContext(runId: UUID()))
            return ToolExecutionResult(output: output, isError: false, duration: ContinuousClock.now - started)
        case .pipeline:
            // Made per call, inside the run, so it journals to the run's
            // ledger as `FoundationModelsProvider`'s does (G2).
            let pipeline = ToolInvocationPipeline(timeout: self.toolTimeout, onInvocation: self.onInvocation)
            let invocation = await pipeline.invoke(
                call,
                effect: tool.definition.effect,
                descriptorHash: tool.definition.descriptorHash,
                inputSchema: tool.definition.inputSchema
            ) {
                try await .json(tool.invoke(call.arguments, ToolContext(runId: UUID())))
            }
            // With guardrails (G7) the model reads the checked text, as
            // FoundationModels' session does; without, the result as
            // before, so other measures don't move.
            guard pipeline.scope?.guardrails != nil else {
                return invocation.result
            }
            return ToolExecutionResult(
                output: .string(invocation.text),
                isError: invocation.result.isError,
                duration: invocation.result.duration
            )
        }
    }
}
