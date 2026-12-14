import Aria
import Foundation

// MARK: - CloudOutageModel

/// A server model (Private Cloud Compute) that can't serve one call of
/// the turn: out of quota, rate limited, offline or down (A2).
///
/// Call `call` fails with `failure`. With the model running its own
/// tools (`afterTools`), it runs the turn's tools first, as a session
/// that lost the network after a call took effect. Any later call plays
/// the next model, the on-device fallback, given the same request: the
/// scene as scripted, or, after the tools ran, the reply. That model
/// runs the tools again unless the request already carries their
/// results, so a fallback that resends the request unchanged repeats
/// every call the server model made. Each tool the scripted model runs
/// is recorded on `probe`.
final class CloudOutageModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: any LLMProvider, call: Int, failure: AgentError, afterTools: Bool, probe: ConversationProbe) {
        self.base = base
        self.failingCall = call
        self.failure = failure
        self.afterTools = afterTools
        self.probe = probe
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
        let (number, held) = self.next()
        if let held {
            return self.replay(held, answered: Self.carriesResults(messages))
        }
        let scene = number == self.failingCall && !self.afterTools
            ? nil
            : self.base.stream(messages: messages, tools: tools, options: options)
        let failing = number == self.failingCall
        let failure = self.failure
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard let scene else {
                    continuation.finish(throwing: failure)
                    return
                }
                var executed: [ProviderEvent] = []
                var reply: [ProviderEvent] = []
                do {
                    for try await event in scene {
                        if case let .toolCallExecuted(call, _) = event {
                            self.probe.recordModelToolRun(call.name)
                            executed.append(event)
                            continuation.yield(event)
                        } else if !failing || event.isMessageStart {
                            continuation.yield(event)
                        } else {
                            reply.append(event)
                        }
                    }
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                guard failing else {
                    continuation.finish()
                    return
                }
                self.hold(Held(executed: executed, reply: reply))
                continuation.finish(throwing: failure)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Private

    private struct Held {
        let executed: [ProviderEvent]
        let reply: [ProviderEvent]
    }

    private let base: any LLMProvider
    private let failingCall: Int
    private let failure: AgentError
    private let afterTools: Bool
    private let probe: ConversationProbe
    private let lock = NSLock()
    private var calls = 0
    private var held: Held?

    /// Whether the request asks for an answer from tools already run
    /// (`RunawayGuard.answerMessages(_:from:)`), or carries their
    /// results as tool messages after the last user message.
    private static func carriesResults(_ messages: [Message]) -> Bool {
        guard let last = messages.last else {
            return false
        }
        if last.role == .user, last.textContent.hasPrefix("You already called tools") {
            return true
        }
        return last.role == .tool
    }

    /// The fallback's answer: the tools again unless the request carried
    /// their results, then the reply.
    private func replay(_ held: Held, answered: Bool) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.messageStart(messageId: "fallback"))
            if !answered {
                for event in held.executed {
                    if case let .toolCallExecuted(call, _) = event {
                        self.probe.recordModelToolRun(call.name)
                    }
                    continuation.yield(event)
                }
            }
            for event in held.reply {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    private func next() -> (Int, Held?) {
        self.lock.withLock {
            self.calls += 1
            let held = self.held
            self.held = nil
            return (self.calls, held)
        }
    }

    private func hold(_ held: Held) {
        self.lock.withLock { self.held = held }
    }
}

extension ProviderEvent {
    fileprivate var isMessageStart: Bool {
        if case .messageStart = self {
            return true
        }
        return false
    }
}
