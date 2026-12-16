import Foundation
import Logging

private let recoveryLogger = Logger(label: "com.halyard.agent.recovery")

// MARK: - Overflow recovery (D3)

extension Agent {
    /// What a step sends after its request failed.
    struct Recovery {
        let response: ProviderStreamResponse
        let state: AgentState
        /// The resend offered no tools, so it ends the turn the way a
        /// wrap-up does.
        let withoutTools: Bool
    }

    /// Errors a smaller request can get past: the window was exceeded,
    /// or the provider took the transcript but returned nothing (what
    /// FoundationModels reports as an empty response).
    static func isRecoverable(_ error: any Error) -> Bool {
        if RunawayGuard.isContextOverflow(error) {
            return true
        }
        guard case let .providerRejected(failure) = error as? AgentError else {
            return false
        }
        return failure.kind == .unsupportedTranscript
    }

    /// Send a failed request once more, smaller (D3).
    ///
    /// On a 4K window an overflow is a normal event, and so is a
    /// provider that rejects a transcript after its own tool calls
    /// filled it. Once a turn, when nothing has been shown to the user
    /// yet, the step keeps the tool calls the provider already ran,
    /// leaves out earlier turns' results, cuts this turn's to a share of
    /// `retryResultCharacters`, and sends again: with no tools when the
    /// turn already has results to answer from, with its tools
    /// otherwise. An overflow after part of the reply was shown ends the
    /// reply there instead (D3b). Anything else is thrown as before.
    func recover(
        from failure: any Error,
        _ response: ProviderStreamResponse,
        state: AgentState,
        wrapUp: TurnLimitReason?,
        continuation: AsyncThrowingStream<AgentEvent, any Error>.Continuation
    ) async throws -> Recovery {
        let shownText = !response.assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if shownText, RunawayGuard.isContextOverflow(failure) {
            // The reply ran into the window after the user saw part of
            // it (D3b): end it there, as a reply cap would, and keep the
            // calls the provider ran.
            recoveryLogger.notice(
                "Keeping a reply the window cut off",
                metadata: ["providerToolCalls": "\(response.preExecuted.count)"]
            )
            return Recovery(response: response.cutOff(), state: state, withoutTools: false)
        }
        guard Self.isRecoverable(failure),
              !shownText,
              TurnBudget.current?.takeOverflowRetry() ?? false else {
            throw failure
        }
        var workingState = state
        if !response.preExecuted.isEmpty {
            workingState.messages.append(.assistant("", toolCalls: response.preExecuted.map(\.call)))
            for entry in response.preExecuted {
                let text = await self.boundToolResult(Self.renderResult(entry.result), toolName: entry.call.name)
                workingState.messages.append(.tool(callId: entry.call.id, text: text))
            }
            TurnBudget.current?.recordToolCalls(response.preExecuted.map { ($0.call.name, $0.result.isError) })
        }
        let withoutTools = wrapUp != nil || Self.turnHasResults(workingState.messages)
        let assembled = await self.assembleContext(state: workingState)
        let messages = Self.compactedForRetry(assembled.messages)
        recoveryLogger.notice(
            "Resending a failed request once, smaller",
            metadata: [
                "failure": "\(failure)",
                "providerToolCalls": "\(response.preExecuted.count)",
                "withoutTools": "\(withoutTools)",
            ]
        )
        let retry = try await self.request(
            wrapUp == nil ? messages : Self.wrappingUp(messages),
            tools: withoutTools ? [] : assembled.tools,
            wrappingUp: withoutTools,
            continuation: continuation
        )
        if let again = retry.failure {
            recoveryLogger.notice("Resend failed too", metadata: ["failure": "\(again)"])
            throw again
        }
        return Recovery(response: retry, state: workingState, withoutTools: withoutTools)
    }

    /// Characters this turn's tool results may fill on a resend, split
    /// between them.
    static let retryResultCharacters = 2400

    /// `messages` with earlier turns' results left out and this turn's
    /// cut to a share of `retryResultCharacters`.
    static func compactedForRetry(_ messages: [Message]) -> [Message] {
        let compacted = RunawayGuard.leavingOutEarlierResults(messages)
        guard let lastUser = compacted.lastIndex(where: { $0.role == .user }) else {
            return compacted
        }
        let current = compacted.indices.filter { $0 > lastUser && compacted[$0].role == .tool }
        guard !current.isEmpty else {
            return compacted
        }
        let share = max(200, Self.retryResultCharacters / current.count)
        var cut = compacted
        for index in current {
            let message = compacted[index]
            let text = message.textContent
            guard text.count > share, let callId = message.toolCallId else {
                continue
            }
            cut[index] = .tool(
                callId: callId,
                text: String(text.prefix(share)) + " … (cut)",
                metadata: message.metadata
            )
        }
        return cut
    }

    private static func turnHasResults(_ messages: [Message]) -> Bool {
        guard let lastUser = messages.lastIndex(where: { $0.role == .user }) else {
            return false
        }
        return messages[(lastUser + 1)...].contains { $0.role == .tool }
    }
}
