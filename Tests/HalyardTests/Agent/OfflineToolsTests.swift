@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - OfflineToolsTests

/// D5: offline, tools that need the network are not offered.
@Suite("Offline turns withhold network tools")
struct OfflineToolsTests {
    // MARK: Internal

    @Test("Offline: the network tool is left out and the system prompt says why")
    func offlineWithholds() async throws {
        let provider = try await Self.run(network: .offline)
        let request = try #require(provider.invocations.first)
        #expect(request.tools.map(\.name) == ["device__set_timer"])
        let system = request.messages.first { $0.role == .system }?.textContent ?? ""
        #expect(system.hasPrefix("Be brief."))
        #expect(system.contains("The device is offline"))
        #expect(system.contains("simplemcp__get_weather"))
    }

    @Test("Online, with no conditions, or with withholding off: every tool, prompt unchanged")
    func otherwiseUnchanged() async throws {
        for provider in try await [
            Self.run(network: .online),
            Self.run(network: nil),
            Self.run(network: .offline, adaptation: DeviceAdaptation(withholdsNetworkToolsOffline: false)),
        ] {
            let request = try #require(provider.invocations.first)
            #expect(request.tools.count == 2)
            #expect(request.messages.first { $0.role == .system }?.textContent == "Be brief.")
        }
    }

    @Test("Tools of unknown network use stay offered offline")
    func unknownStaysOffered() {
        let tool = AnyTool(definition: ToolDefinition(name: "x", description: "", inputSchema: .object(properties: [:]))) { _, _ in .null }
        #expect(DeviceAdaptation.standard.offlineNote(for: [tool], under: DeviceConditions(network: .offline)) == nil)
    }

    // MARK: Private

    private static func run(
        network: DeviceConditions.Network?,
        adaptation: DeviceAdaptation = .standard
    ) async throws -> MockLLMProvider {
        let provider = MockLLMProvider(scenes: [.text("Done.")])
        let tools = [ConversationFixtures.networkWeather, ConversationFixtures.localTimer].map(\.anyTool)
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: tools,
            systemPrompt: "Be brief.",
            deviceConditions: network.map { FixedDeviceConditions(DeviceConditions(network: $0)) },
            deviceAdaptation: adaptation
        ))
        for try await _ in agent.stream(.message(.user("Set a timer"))) {}
        return provider
    }
}
