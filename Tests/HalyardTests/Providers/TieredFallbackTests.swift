import Foundation
import Testing
@testable import Halyard
import HalyardTesting

// MARK: - TieredFallbackTests

/// A server model with the on-device model behind it (A2).
@Suite("Server model fallback")
struct TieredFallbackTests {
    // MARK: Internal

    @Test("an outage hands the turn to the fallback")
    func outageFallsBack() async throws {
        let primary = FailingModel(failure: Self.failure(.quotaExceeded))
        let fallback = MockLLMProvider(scenes: [.text("from the phone")])
        let tiered = TieredLLMProvider.withFallback(primary: primary, fallback: fallback)

        let (events, error) = await Self.collect(tiered.stream(messages: [.user("hi")], tools: [], options: .init()))

        #expect(error == nil)
        #expect(Self.text(in: events) == "from the phone")
        #expect(fallback.invocations.count == 1)
    }

    @Test("an overflow or an empty answer is the server model's own", arguments: [true, false])
    func nonOutageStays(overflow: Bool) async throws {
        let primary: any LLMProvider = overflow
            ? FailingModel(failure: Self.failure(.contextWindowExceeded))
            : MockLLMProvider(scenes: [.init([.messageStop(.endTurn)])])
        let fallback = MockLLMProvider(scenes: [.text("should not run")])
        let tiered = TieredLLMProvider.withFallback(primary: primary, fallback: fallback)

        let (_, error) = await Self.collect(tiered.stream(messages: [.user("hi")], tools: [], options: .init()))

        #expect(fallback.invocations.isEmpty)
        #expect((error != nil) == overflow)
    }

    @Test("tools the server model ran are reported once and not run again")
    func executedToolsCarryOver() async throws {
        let call = ToolCall(id: "c1", name: "send_email", arguments: .object(["to": .string("Ana")]))
        let result = ToolExecutionResult(output: .string("sent"), isError: false)
        let primary = FailingModel(
            events: [.messageStart(messageId: "p"), .toolCallExecuted(call: call, result: result)],
            failure: Self.failure(.networkUnavailable)
        )
        let fallback = MockLLMProvider(scenes: [.text("Sent it to Ana.")])
        let tiered = TieredLLMProvider.withFallback(primary: primary, fallback: fallback)

        let (events, error) = await Self.collect(tiered.stream(
            messages: [.user("Email Ana")],
            tools: [],
            options: .init()
        ))

        #expect(error == nil)
        let executed = events.filter { event in
            if case .toolCallExecuted = event {
                return true
            }
            return false
        }
        #expect(executed.count == 1)
        #expect(Self.text(in: events) == "Sent it to Ana.")
        let sent = try #require(fallback.invocations.first?.messages.last)
        #expect(sent.role == .user)
        #expect(sent.textContent.contains("send_email: sent"))
    }

    @Test("after a quota failure the server model is passed over until its reset")
    func quotaCoolsDown() async throws {
        let clock = TestClock()
        let reset = clock.start.addingTimeInterval(600)
        let cooldown = ProviderCooldown(now: { clock.now })
        let primary = FailingModel(failure: Self.failure(.quotaExceeded, retryAfter: reset))
        let fallback = MockLLMProvider(scenes: [.text("one"), .text("two"), .text("three")])
        let tiered = TieredLLMProvider.withFallback(primary: primary, fallback: fallback, cooldown: cooldown)

        _ = await Self.collect(tiered.stream(messages: [.user("1")], tools: [], options: .init()))
        _ = await Self.collect(tiered.stream(messages: [.user("2")], tools: [], options: .init()))
        #expect(primary.calls == 1)

        clock.advance(by: 601)
        _ = await Self.collect(tiered.stream(messages: [.user("3")], tools: [], options: .init()))
        #expect(primary.calls == 2)
        #expect(fallback.invocations.count == 3)
    }

    @Test("an unclassified failure falls back unless told not to", arguments: [true, false])
    func unclassifiedFallsBack(escalates: Bool) async throws {
        let primary = FailingModel(failure: Self.failure(.unknown))
        let fallback = MockLLMProvider(scenes: [.text("from the phone")])
        let tiered = TieredLLMProvider(
            tiers: [primary, fallback],
            policy: OutageEscalationPolicy(escalatesOnUnclassified: escalates)
        )

        let (events, error) = await Self.collect(tiered.stream(messages: [.user("hi")], tools: [], options: .init()))

        #expect((error == nil) == escalates)
        #expect(Self.text(in: events) == (escalates ? "from the phone" : ""))
    }

    @Test("a cancelled attempt doesn't fall back")
    func cancellationStays() {
        let policy = OutageEscalationPolicy()
        for error in [AgentError.cancelled as any Error, CancellationError()] {
            let outcome = AttemptOutcome(
                text: "",
                toolCalls: [],
                knownToolNames: [],
                finishReason: nil,
                error: error,
                emittedVisibleOutput: false,
                tierIndex: 0
            )
            #expect(!policy.shouldEscalate(outcome))
        }
    }

    @Test("a network failure doesn't pass the server model over")
    func networkFailureDoesNotCool() async throws {
        let cooldown = ProviderCooldown()
        cooldown.record(AgentError.providerRejected(Self.failure(.networkUnavailable)), tier: 0)
        #expect(!cooldown.isCoolingDown(0))
        cooldown.record(AgentError.providerRejected(Self.failure(.rateLimited)), tier: 0)
        #expect(cooldown.isCoolingDown(0))
        // A refused session (no entitlement) cools down too.
        cooldown.record(AgentError.providerRejected(Self.failure(.providerUnavailable)), tier: 1)
        #expect(cooldown.isCoolingDown(1))
    }

    @Test("outage kinds")
    func outageKinds() {
        let outages: [ProviderFailureKind] = [
            .providerUnavailable, .assetsUnavailable, .rateLimited, .quotaExceeded,
            .networkUnavailable, .serviceUnavailable, .timedOut,
        ]
        for kind in outages {
            #expect(kind.isOutage, "\(kind)")
        }
        for kind in [ProviderFailureKind.contextWindowExceeded, .safetyRejected, .invalidOutput, .unknown] {
            #expect(!kind.isOutage, "\(kind)")
        }
    }

    // MARK: Private

    private final class TestClock: @unchecked Sendable {
        let start = Date(timeIntervalSince1970: 1_000_000)
        private let lock = NSLock()
        private var offset: TimeInterval = 0

        var now: Date {
            self.lock.withLock { self.start.addingTimeInterval(self.offset) }
        }

        func advance(by seconds: TimeInterval) {
            self.lock.withLock { self.offset += seconds }
        }
    }

    /// Streams `events`, then fails with `failure`, every call.
    private final class FailingModel: LLMProvider, @unchecked Sendable {
        init(events: [ProviderEvent] = [], failure: ProviderFailure) {
            self.events = events
            self.failure = failure
        }

        let events: [ProviderEvent]
        let failure: ProviderFailure
        private let lock = NSLock()
        private var count = 0

        var calls: Int {
            self.lock.withLock { self.count }
        }

        var capabilities: ProviderCapabilities {
            ProviderCapabilities(modelIdentifier: "server")
        }

        func stream(
            messages _: [Message],
            tools _: [ToolDefinition],
            options _: GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.lock.withLock { self.count += 1 }
            let events = self.events
            let error = AgentError.providerRejected(self.failure)
            return AsyncThrowingStream { continuation in
                for event in events {
                    continuation.yield(event)
                }
                continuation.finish(throwing: error)
            }
        }
    }

    private static func failure(_ kind: ProviderFailureKind, retryAfter: Date? = nil) -> ProviderFailure {
        ProviderFailure(kind: kind, message: "\(kind)", retryAfter: retryAfter)
    }

    private static func text(in events: [ProviderEvent]) -> String {
        events.compactMap { event in
            if case let .textDelta(chunk) = event { chunk } else { nil }
        }.joined()
    }

    private static func collect(
        _ stream: AsyncThrowingStream<ProviderEvent, any Error>
    ) async -> ([ProviderEvent], (any Error)?) {
        var events: [ProviderEvent] = []
        do {
            for try await event in stream {
                events.append(event)
            }
        } catch {
            return (events, error)
        }
        return (events, nil)
    }
}
