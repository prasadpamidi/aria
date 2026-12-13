import Foundation

// MARK: - RunawayGuardedProvider

/// `base` with a `RunawayGuard` in front: a silent attempt is sent
/// again, then once with no tools; an attempt that stalls after tools
/// it ran is answered from their results.
///
/// For providers whose tool calls come back as events (`toolCallStart`
/// for tools the caller runs, `toolCallExecuted` for tools the provider
/// ran), which is how the guard sees progress.
/// `FoundationModelsProvider` runs tools inside its own session and
/// guards itself, marking progress from inside each tool; don't wrap
/// it in this as well.
public struct RunawayGuardedProvider: LLMProvider {
    // MARK: Lifecycle

    public init(
        _ base: any LLMProvider,
        guard runawayGuard: RunawayGuard = RunawayGuard(),
        onRetry: (@Sendable (RunawayGuard.Retry) -> Void)? = nil
    ) {
        self.base = base
        self.runawayGuard = runawayGuard
        self.onRetry = onRetry
    }

    // MARK: Public

    public var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    public func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let base = self.base
        return self.runawayGuard.stream(offersTools: !tools.isEmpty, onRetry: self.onRetry) { attempt, _ in
            base.stream(
                messages: Self.messages(messages, for: attempt),
                tools: attempt.offersTools ? tools : [],
                options: options
            )
        }
    }

    public func stream(
        messages: [Message],
        executableTools: [AnyTool],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let base = self.base
        return self.runawayGuard.stream(offersTools: !executableTools.isEmpty, onRetry: self.onRetry) { attempt, _ in
            base.stream(
                messages: Self.messages(messages, for: attempt),
                executableTools: attempt.offersTools ? executableTools : [],
                options: options
            )
        }
    }

    // MARK: Private

    private let base: any LLMProvider
    private let runawayGuard: RunawayGuard
    private let onRetry: (@Sendable (RunawayGuard.Retry) -> Void)?

    private static func messages(_ messages: [Message], for attempt: RunawayGuard.Attempt) -> [Message] {
        if case let .answerFromResults(calls) = attempt {
            return RunawayGuard.answerMessages(messages, from: calls)
        }
        return messages
    }
}
