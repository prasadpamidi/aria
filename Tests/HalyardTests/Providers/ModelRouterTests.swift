import Foundation
import Testing
@testable import Halyard
import HalyardTesting

// MARK: - ModelRouterTests

@Suite("Model router")
struct ModelRouterTests {
    // MARK: Internal

    @Test("conditions and size pick the tier", arguments: [
        (DeviceConditions.normal, 1000, ModelTier.onDevice),
        (DeviceConditions(thermal: .fair), 1000, .onDevice),
        (DeviceConditions(thermal: .serious), 1000, .privateCloud),
        (DeviceConditions(thermal: .critical), 1000, .privateCloud),
        (DeviceConditions(lowPower: true), 1000, .privateCloud),
        (DeviceConditions(network: .offline), 1000, .onDevice),
        (DeviceConditions(thermal: .critical, network: .offline), 1000, .onDevice),
        (DeviceConditions.normal, 3500, .privateCloud),
        (DeviceConditions(network: .offline), 12000, .onDevice),
    ])
    func picksTier(conditions: DeviceConditions, tokens: Int, tier: ModelTier) {
        let router = Self.router()
        #expect(router.route(conditions: conditions, promptTokens: tokens).tier == tier)
    }

    @Test("a turn needing 12K goes to Private Cloud Compute, built for its window")
    func largeTurnRoutesOffDevice() {
        let route = Self.router().route(conditions: .normal, promptTokens: 12000)
        #expect(route.tier == .privateCloud)
        #expect(route.reason == .needsLargerWindow(needed: 12768, onDevice: 4096))
        #expect(route.ladder == [.privateCloud, .onDevice])
        let budget = route.budget(from: ContextBudget(total: 4096, reservedForOutput: 768, maxTools: 6))
        #expect(budget.total == 32768)
        #expect(budget.reservedForOutput == 768)
        #expect(budget.maxTools == 6)
    }

    @Test("without a server model every turn stays on device")
    func onDeviceOnly() {
        let router = ModelRouter(onDevice: Self.model(window: 4096))
        let route = router.route(conditions: DeviceConditions(thermal: .serious), promptTokens: 12000)
        #expect(route.tier == .onDevice)
        #expect(route.reason == .unavailable(.privateCloud))
    }

    @Test("a paid model is used only when the policy allows it")
    func paidCloudNeedsPolicy() {
        let cloud = Self.model(window: 128_000)
        let closed = ModelRouter(onDevice: Self.model(window: 4096), cloud: cloud)
        #expect(closed.route(conditions: .normal, promptTokens: 12000).ladder == [.onDevice])
        let open = ModelRouter(
            onDevice: Self.model(window: 4096),
            cloud: cloud,
            policy: RoutingPolicy(usesPaidCloud: true)
        )
        #expect(open.route(conditions: .normal, promptTokens: 12000).ladder == [.cloud, .onDevice])
    }

    @Test("off device the turn is neither refused nor capped for heat")
    func offDeviceAdaptation() {
        let route = Self.router().route(conditions: DeviceConditions(thermal: .critical), promptTokens: 100)
        let adaptation = route.adaptation(.standard)
        #expect(!adaptation.refuses(DeviceConditions(thermal: .critical)))
        let limits = adaptation.limits(.standard, under: DeviceConditions(thermal: .critical))
        #expect((limits.outputTokensPerCall ?? .max) > 384)
        let onDevice = Self.router().route(conditions: DeviceConditions(thermal: .fair), promptTokens: 100)
        #expect(onDevice.adaptation(.standard).refuses(DeviceConditions(thermal: .critical)))
    }

    @Test("a server out of quota is passed over on the next turn")
    func quotaCoolsTheTier() async throws {
        let cooldown = ProviderCooldown()
        let server = FailingServer()
        let router = ModelRouter(
            onDevice: MockLLMProvider(scenes: [.text("one"), .text("two")]),
            privateCloud: server,
            cooldown: cooldown
        )
        let first = router.route(conditions: DeviceConditions(thermal: .serious), promptTokens: 100)
        #expect(first.tier == .privateCloud)
        for try await _ in first.provider.stream(messages: [.user("hi")], tools: [], options: .init()) {}
        let second = router.route(conditions: DeviceConditions(thermal: .serious), promptTokens: 100)
        #expect(second.tier == .onDevice)
        #expect(second.reason == .unavailable(.privateCloud))
        #expect(server.calls == 1)
    }

    @Test("a fallback with a smaller window gets the request cut to fit")
    func fallbackFitsItsWindow() async throws {
        let device = MockLLMProvider(scenes: [.text("short answer")])
        let tiered = TieredLLMProvider(
            tiers: [FailingServer(), WindowedStub(device, window: 1000)],
            policy: OutageEscalationPolicy(),
            fittingEachTier: HeuristicTokenCounter()
        )
        let long = String(repeating: "word ", count: 400)
        var messages: [Message] = [.system("Be brief.")]
        for index in 0..<10 {
            messages += [.user("question \(index) \(long)"), .assistant("answer \(index)")]
        }
        messages.append(.user("last question"))
        for try await _ in tiered.stream(messages: messages, tools: [], options: .init()) {}
        let sent = try #require(device.invocations.first?.messages)
        #expect(sent.first?.role == .system)
        #expect(sent.last?.textContent == "last question")
        let tokens = sent.reduce(0) { $0 + HeuristicTokenCounter().count(message: $1) }
        #expect(tokens <= 1000 - 768)
        #expect(tiered.capabilities.modelIdentifier == "server")
    }

    // MARK: Private

    private final class FailingServer: LLMProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var calls: Int {
            self.lock.withLock { self.count }
        }

        var capabilities: ProviderCapabilities {
            ProviderCapabilities(modelIdentifier: "server", maxContextTokens: 32768, usableContextTokens: 32768)
        }

        func stream(
            messages _: [Message],
            tools _: [ToolDefinition],
            options _: GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.lock.withLock { self.count += 1 }
            return AsyncThrowingStream {
                $0.finish(throwing: AgentError.providerRejected(ProviderFailure(kind: .quotaExceeded, message: "quota")))
            }
        }
    }

    private struct WindowedStub: LLMProvider {
        init(_ base: any LLMProvider, window: Int) {
            self.base = base
            self.window = window
        }

        let base: any LLMProvider
        let window: Int

        var capabilities: ProviderCapabilities {
            ProviderCapabilities(modelIdentifier: "device", maxContextTokens: self.window, usableContextTokens: self.window)
        }

        func stream(
            messages: [Message],
            tools: [ToolDefinition],
            options: GenerationOptions
        ) -> AsyncThrowingStream<ProviderEvent, any Error> {
            self.base.stream(messages: messages, tools: tools, options: options)
        }
    }

    private static func model(window: Int) -> any LLMProvider {
        WindowedStub(MockLLMProvider(scenes: []), window: window)
    }

    private static func router() -> ModelRouter {
        ModelRouter(onDevice: Self.model(window: 4096), privateCloud: Self.model(window: 32768))
    }
}
