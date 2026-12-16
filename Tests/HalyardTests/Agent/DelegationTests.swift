@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - DelegationTests

/// H6: a research task with three large results, done directly and
/// through `delegate`. With delegation the parent's request stays small,
/// the digest is short, and the child's calls count against the turn.
@Suite("Delegate keeps large results out of the parent's window")
struct DelegationTests {
    // MARK: Internal

    /// A 4K on-device window.
    static let window = 4096

    @Test("H6: parent request under 60% of the window, digest ≤ 200 tokens, calls within budget")
    func delegationKeepsTheParentSmall() async throws {
        // Control: the parent fetches three large pages itself.
        let direct = MockLLMProvider(scenes: Self.threeFetches(prefix: "d") + [.text("Here is what I found.")])
        _ = try await Self.run(Agent(config: AgentConfig(
            provider: direct,
            tools: [Self.fetch.anyTool],
            turnLimits: Self.limits
        )))
        let directPeak = direct.invocations.map { Self.tokens($0.messages) }.max() ?? 0

        // Delegated: the child fetches; the parent reads the digest.
        let child = MockLLMProvider(scenes: Self.threeFetches(prefix: "c") + [.text(Self.longAnswer)])
        let delegation = Delegation(provider: child, tools: [Self.fetch.anyTool])
        let parent = MockLLMProvider(scenes: [
            .toolCall(id: "p1", name: Delegation.toolName, arguments: ["task": "Compare the three pages."]),
            .text("The three pages agree."),
        ])
        let (answer, finish) = try await Self.run(Agent(config: AgentConfig(
            provider: parent,
            tools: [delegation.tool],
            turnLimits: Self.limits
        )))
        #expect(answer == "The three pages agree.")
        #expect(finish == .endTurn)

        let delegatedPeak = parent.invocations.map { Self.tokens($0.messages) }.max() ?? 0
        let digest = try #require(Self.digest(in: parent))
        let totalCalls = parent.invocations.count + child.invocations.count

        #expect(directPeak > Self.window * 60 / 100, "control should overflow the 60% line (\(directPeak))")
        #expect(delegatedPeak < Self.window * 60 / 100, "parent peak \(delegatedPeak) tokens")
        #expect((digest.count + 3) / 4 <= 200, "digest \(digest.count) characters")
        #expect(totalCalls <= Self.limits.modelCalls ?? .max, "\(totalCalls) model calls")
        #expect(child.invocations.count == 4)
    }

    @Test("The child gets what the turn has left, keeping one call for the parent's answer")
    func childSharesTheTurnBudget() async throws {
        let child = MockLLMProvider(scenes: Self.threeFetches(prefix: "c") + [.text("Partial.")])
        let delegation = Delegation(provider: child, tools: [Self.fetch.anyTool])
        let parent = MockLLMProvider(scenes: [
            .toolCall(id: "p1", name: Delegation.toolName, arguments: ["task": "Compare the pages."]),
            .text("Done."),
        ])
        let (answer, _) = try await Self.run(Agent(config: AgentConfig(
            provider: parent,
            tools: [delegation.tool],
            turnLimits: TurnLimits(modelCalls: 4)
        )))
        // 4 calls: the parent's first, then 2 for the child (one kept
        // for the parent's answer), then the parent's answer.
        #expect(child.invocations.count == 2)
        #expect(child.invocations.last?.tools.isEmpty == true)
        #expect(parent.invocations.count == 2)
        #expect(answer == "Done.")
    }

    @Test("A child can't delegate again")
    func depthIsOne() async throws {
        let delegation = Delegation(provider: MockLLMProvider(scenes: []), tools: [])
        await #expect(throws: AgentError.self) {
            try await Delegation.$inChild.withValue(true) {
                try await delegation.run(task: "anything")
            }
        }
        #expect(delegation.tool.definition.inputSchema != .null)
        #expect(Delegation(provider: MockLLMProvider(), tools: [delegation.tool]).tools.isEmpty)
    }

    @Test("A long final answer is cut to the digest size at a word")
    func digestIsBounded() {
        let digest = Delegation.digest(Self.longAnswer, tokens: 50)
        #expect(digest.count <= 200)
        #expect(digest.hasSuffix("…"))
        #expect(Delegation.digest("Short.", tokens: 50) == "Short.")
    }

    // MARK: Private

    private static let limits = TurnLimits(modelCalls: 8)

    private static let fetch = ScriptedTool(
        ToolDefinition(
            name: "web__fetch",
            description: "Fetch a web page as text.",
            inputSchema: .object(properties: ["url": .string(description: "The page.")], required: ["url"])
        ),
        output: ["text": .string(String(repeating: "Opening hours, prices and reviews for the museum. ", count: 80))]
    )

    private static let longAnswer = String(
        repeating: "The first page lists prices, the second lists hours, and the third has reviews. ",
        count: 20
    )

    private static func threeFetches(prefix: String) -> [MockLLMProvider.Scene] {
        (1...3).map { index in
            .toolCall(id: "\(prefix)\(index)", name: "web__fetch", arguments: ["url": .string("https://example.com/\(index)")])
        }
    }

    private static func tokens(_ messages: [Message]) -> Int {
        (messages.map(\.textContent).joined().count + 3) / 4
    }

    private static func digest(in provider: MockLLMProvider) -> String? {
        let tool = provider.invocations.last?.messages.last { $0.role == .tool }
        guard let text = tool?.textContent, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return object["digest"] as? String
    }

    private static func run(_ agent: Agent) async throws -> (String, FinishReason?) {
        var answer = ""
        var finish: FinishReason?
        for try await event in agent.stream(.message(.user("Research the museum."))) {
            switch event {
            case .stepStart:
                answer = ""
            case let .textDelta(delta):
                answer += delta
            case let .finish(reason):
                finish = reason
            default:
                break
            }
        }
        return (answer, finish)
    }
}
