@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - OverflowRecoveryTests

/// D3: a request the model could not take is sent once more, smaller.
@Suite("Overflow recovery sends a failed request once more")
struct OverflowRecoveryTests {
    // MARK: Internal

    @Test("An overflow after a tool result is resent without tools and the turn answers")
    func overflowAfterToolResult() async throws {
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "simplemcp__get_weather", arguments: ["city": "Rome"]),
            .text("Clear."),
        ])
        let model = Failing(provider, failOn: [2], with: Self.overflow)
        let agent = Agent(config: AgentConfig(provider: model, tools: [ConversationFixtures.weatherTool]))
        let answer = try await Self.run(agent)
        #expect(answer == "Clear.")
        #expect(provider.invocations.count == 2)
        #expect(provider.invocations.last?.tools.isEmpty == true)
    }

    @Test("A plain turn that comes back empty is resent and answers")
    func emptyResponseResent() async throws {
        let provider = MockLLMProvider(scenes: [.text("Hello.")])
        let empty = AgentError.providerRejected(ProviderFailure(kind: .unsupportedTranscript, message: "empty"))
        let agent = Agent(config: AgentConfig(provider: Failing(provider, failOn: [1], with: empty)))
        #expect(try await Self.run(agent) == "Hello.")
    }

    @Test("Only once a turn, only for overflow-like errors, and not when retries are off")
    func limits() async throws {
        let twice = MockLLMProvider(scenes: [.text("Hello.")])
        let agent = Agent(config: AgentConfig(provider: Failing(twice, failOn: [1, 2], with: Self.overflow)))
        await #expect(throws: AgentError.self) { try await Self.run(agent) }

        let rateLimited = AgentError.providerRejected(ProviderFailure(kind: .rateLimited, message: "slow down"))
        let other = Agent(config: AgentConfig(provider: Failing(
            MockLLMProvider(scenes: [.text("Hello.")]),
            failOn: [1],
            with: rateLimited
        )))
        await #expect(throws: AgentError.self) { try await Self.run(other) }

        let off = Agent(config: AgentConfig(
            provider: Failing(MockLLMProvider(scenes: [.text("Hello.")]), failOn: [1], with: Self.overflow),
            turnLimits: TurnLimits(overflowRetries: 0)
        ))
        await #expect(throws: AgentError.self) { try await Self.run(off) }
    }

    @Test("A reply the window cut off after text was shown ends there, not resent and not an error")
    func textShownIsKept() async throws {
        let model = TextThenFail(Self.overflow)
        let history = InMemoryChatHistory()
        let agent = Agent(config: AgentConfig(
            provider: model,
            threadId: "t",
            middleware: [HistoryMiddleware(history: history)]
        ))
        let answer = try await Self.run(agent)
        #expect(answer == "Partly")
        #expect(model.calls == 1)
        let saved = try await history.messages(threadId: "t")
        #expect(saved.last?.role == .assistant)
        #expect(saved.last?.textContent == "Partly")
    }

    @Test("Any other failure after text was shown is still thrown")
    func otherFailureAfterTextThrows() async throws {
        let model = TextThenFail(.providerRejected(ProviderFailure(kind: .unsupportedTranscript, message: "empty")))
        let agent = Agent(config: AgentConfig(provider: model))
        await #expect(throws: AgentError.self) { try await Self.run(agent) }
        #expect(model.calls == 1)
    }

    @Test("The resend leaves out earlier turns' results and cuts this turn's")
    func compaction() {
        let long = String(repeating: "x", count: 5000)
        let messages: [Message] = [
            .user("first"),
            .assistant("", toolCalls: [ToolCall(id: "a", name: "t", arguments: .object([:]))]),
            .tool(callId: "a", text: "old result"),
            .assistant("done"),
            .user("second"),
            .assistant("", toolCalls: [ToolCall(id: "b", name: "t", arguments: .object([:]))]),
            .tool(callId: "b", text: long),
        ]
        let compacted = Agent.compactedForRetry(messages)
        #expect(compacted[2].textContent == RunawayGuard.omittedResult)
        #expect(compacted[6].textContent.count < 2500)
        #expect(compacted[6].textContent.hasSuffix("(cut)"))
        #expect(compacted.count == messages.count)
    }

    // MARK: Private

    private static let overflow = AgentError.providerRejected(ProviderFailure(
        kind: .contextWindowExceeded,
        message: "Provided 4,100 tokens, but the maximum allowed is 4,096."
    ))

    private static func run(_ agent: Agent) async throws -> String {
        var answer = ""
        for try await event in agent.stream(.message(.user("weather in Rome?"))) {
            if case let .textDelta(delta) = event {
                answer += delta
            }
        }
        return answer
    }
}

// MARK: - Helpers

/// Fails the listed calls (counted from 1) without playing a scene.
private final class Failing: LLMProvider, @unchecked Sendable {
    init(_ base: MockLLMProvider, failOn: Set<Int>, with error: AgentError) {
        self.base = base
        self.failOn = failOn
        self.error = error
    }

    let base: MockLLMProvider
    let failOn: Set<Int>
    let error: AgentError
    private let lock = NSLock()
    private var count = 0

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let number = self.lock.withLock {
            self.count += 1
            return self.count
        }
        guard !self.failOn.contains(number) else {
            let error = self.error
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return self.base.stream(messages: messages, tools: tools, options: options)
    }
}

/// Streams some text, then fails.
private final class TextThenFail: LLMProvider, @unchecked Sendable {
    init(_ error: AgentError) {
        self.error = error
    }

    let error: AgentError
    private let lock = NSLock()
    private var count = 0

    var calls: Int {
        self.lock.withLock { self.count }
    }

    var capabilities: ProviderCapabilities {
        .mockDefault
    }

    func stream(
        messages _: [Message],
        tools _: [ToolDefinition],
        options _: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        self.lock.withLock { self.count += 1 }
        let error = self.error
        return AsyncThrowingStream { continuation in
            continuation.yield(.textDelta("Partly"))
            continuation.finish(throwing: error)
        }
    }
}
