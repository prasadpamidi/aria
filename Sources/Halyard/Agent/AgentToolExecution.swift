import Foundation
import Tracing

// MARK: - Tool execution

extension Agent {
    /// Execute tool calls and return the resulting `tool` messages.
    ///
    /// Honors `AgentConfig.parallelToolCalls`: parallel execution uses a
    /// `ThrowingTaskGroup` and preserves call order in the returned
    /// messages. Each tool execution is wrapped in a per-tool timeout
    /// derived from `AgentConfig.toolTimeout`.
    ///
    /// A call to a name no registered tool has (a model inventing
    /// `weather_lookup` when it was offered `get_weather`) does not end
    /// the run. It gets a failed result naming the tools offered on
    /// this step, and the model reads it on the next step. See
    /// `ToolFailure.unknownTool(named:offered:)`.
    func executeToolCalls(
        _ calls: [ToolCall],
        offered: [String],
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> [Message] {
        guard !calls.isEmpty else {
            return []
        }

        let parallel = self.config.parallelToolCalls
            && self.config.provider.capabilities.supportsParallelToolCalls

        if parallel, calls.count > 1 {
            return try await self.runToolsInParallel(calls, offered: offered, continuation: continuation)
        }
        return try await self.runToolsSequentially(calls, offered: offered, continuation: continuation)
    }

    private func runToolsSequentially(
        _ calls: [ToolCall],
        offered: [String],
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> [Message] {
        var messages: [Message] = []
        for call in calls {
            try Task.checkCancellation()
            let message = try await self.executeOne(call: call, offered: offered, continuation: continuation)
            messages.append(message)
        }
        return messages
    }

    private func runToolsInParallel(
        _ calls: [ToolCall],
        offered: [String],
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> [Message] {
        try await withThrowingTaskGroup(of: (Int, Message).self) { group in
            for (index, call) in calls.enumerated() {
                group.addTask {
                    let message = try await self.executeOne(
                        call: call,
                        offered: offered,
                        continuation: continuation
                    )
                    return (index, message)
                }
            }
            var indexed: [(Int, Message)] = []
            for try await pair in group {
                indexed.append(pair)
            }
            indexed.sort { $0.0 < $1.0 }
            return indexed.map(\.1)
        }
    }

    private func executeOne(
        call: ToolCall,
        offered: [String],
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> Message {
        try await withSpan(HalyardSemConv.Span.toolExecute, ofKind: .internal) { span in
            span.attributes[HalyardSemConv.GenAI.toolName] = call.name
            span.attributes[HalyardSemConv.GenAI.toolCallId] = call.id
            return try await self.executeOneSpanned(
                call: call,
                offered: offered,
                continuation: continuation,
                span: span
            )
        }
    }

    private func executeOneSpanned(
        call: ToolCall,
        offered: [String],
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation,
        span: Span
    ) async throws -> Message {
        guard let tool = config.tool(named: call.name) else {
            return self.reportUnknownTool(call: call, offered: offered, continuation: continuation, span: span)
        }

        continuation.yield(.toolExecutionStart(callId: call.id))
        let invocation = await self.toolPipeline.invoke(
            call,
            effect: tool.definition.effect,
            descriptorHash: tool.definition.descriptorHash,
            inputSchema: tool.definition.inputSchema
        ) {
            try await .json(tool.invoke(call.arguments, ToolContext(runId: UUID())))
        }
        let result = invocation.result
        continuation.yield(.toolExecutionEnd(callId: call.id, result: result))
        TurnBudget.current?.recordToolCalls([(call.name, result.isError)])

        HalyardMetrics.toolExecutionsTotal(name: call.name, isError: result.isError).increment()
        HalyardMetrics.toolDuration(name: call.name)
            .record(Self.seconds(in: result.duration))
        if result.isError {
            span.setStatus(SpanStatus(code: .error))
        }
        return Message.tool(callId: call.id, text: invocation.text)
    }

    /// The pipeline this agent runs tool calls through: its timeout,
    /// its result policy and its observer (G1).
    var toolPipeline: ToolInvocationPipeline {
        ToolInvocationPipeline(
            timeout: self.config.toolTimeout,
            resultPolicy: self.resolvedToolResultPolicy,
            readerAvailable: self.config.tool(named: ReadToolResultTool.name) != nil,
            onInvocation: self.config.onToolInvocation
        )
    }

    /// Answer a call to a tool that isn't registered with a failed
    /// result instead of ending the run.
    ///
    /// The name is the model's invention, so it stays out of the
    /// per-tool metrics, whose labels would otherwise grow with every
    /// name a model makes up. The span still records it.
    private func reportUnknownTool(
        call: ToolCall,
        offered: [String],
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation,
        span: Span
    ) -> Message {
        let result = ToolExecutionResult(
            output: .object(["error": .string("No tool named \"\(call.name)\".")]),
            isError: true,
            duration: .zero
        )
        continuation.yield(.toolExecutionStart(callId: call.id))
        continuation.yield(.toolExecutionEnd(callId: call.id, result: result))
        TurnBudget.current?.recordToolCalls([(call.name, true)])
        span.setStatus(SpanStatus(code: .error))
        return Message.tool(
            callId: call.id,
            text: ToolFailure.unknownTool(named: call.name, offered: offered)
        )
    }

    /// Convert a `Duration` to a `Double` second count for metrics
    /// recording. `Duration.components` returns `(seconds, attoseconds)`.
    private static func seconds(in duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) * 1e-18
    }
}
