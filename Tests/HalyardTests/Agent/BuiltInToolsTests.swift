@testable import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - BuiltInToolsTests

/// H5: `ask_user` ends the turn on its question and the next message
/// answers it; `update_plan` records a plan; both cost nothing when off.
@Suite("Built-in ask_user and update_plan")
struct BuiltInToolsTests {
    // MARK: Internal

    @Test("ask_user ends the turn with its question; the answer resumes with no repeated call")
    func askUserParksAndResumes() async throws {
        let history = InMemoryChatHistory()
        let first = MockLLMProvider(scenes: [
            .toolCall(
                id: "q1",
                name: BuiltInTools.askUserName,
                arguments: ["question": "Which city do you mean?", "options": ["Rome", "Paris"]]
            ),
        ])
        let (asked, firstFinish) = try await Self.run(
            Self.agent(first, history: history),
            "What's the weather like there?"
        )
        #expect(asked == "Which city do you mean?")
        #expect(firstFinish == .endTurn)
        #expect(first.invocations.count == 1)
        let parked = try await history.messages(threadId: "t")
        #expect(parked.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(parked.last?.textContent == "Which city do you mean?")
        #expect(parked.last?.metadata[BuiltInTools.askedQuestionKey] == .array([.string("Rome"), .string("Paris")]))

        // A new agent over the same history, as after a relaunch.
        let second = MockLLMProvider(scenes: [
            .toolCall(id: "w1", name: "simplemcp__get_weather", arguments: ["city": "Rome"]),
            .text("Sunny in Rome."),
        ])
        let (answer, _) = try await Self.run(Self.agent(second, history: history), "Rome")
        #expect(answer == "Sunny in Rome.")
        let read = try #require(second.invocations.first).messages
        let texts = read.filter { $0.role != .system }.map(\.textContent)
        #expect(texts.suffix(2) == ["Which city do you mean?", "Rome"])
        let calls = try await history.messages(threadId: "t").flatMap(\.toolCalls).map(\.name)
        #expect(calls == [BuiltInTools.askUserName, "simplemcp__get_weather"])
    }

    @Test("A malformed ask_user is a failed call and the turn goes on")
    func emptyQuestionDoesNotEndTheTurn() async throws {
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "q1", name: BuiltInTools.askUserName, arguments: ["question": "  "]),
            .text("Rome is sunny."),
        ])
        let (answer, finish) = try await Self.run(Self.agent(provider, history: InMemoryChatHistory()), "Weather?")
        #expect(answer == "Rome is sunny.")
        #expect(finish == .endTurn)
        #expect(provider.invocations.count == 2)
    }

    @Test("A model that writes the question and calls ask_user shows it once")
    func questionAlreadyInTheReply() async throws {
        let provider = MockLLMProvider(scenes: [
            MockLLMProvider.Scene([
                .messageStart(messageId: "m"),
                .textDelta("Which city do you mean?"),
                .toolCallStart(ToolCall(
                    id: "q1",
                    name: BuiltInTools.askUserName,
                    arguments: ["question": "Which city do you mean?"]
                )),
                .toolCallEnd(id: "q1"),
                .messageStop(.toolUse),
            ]),
        ])
        let (asked, _) = try await Self.run(Self.agent(provider, history: InMemoryChatHistory()), "Weather?")
        #expect(asked == "Which city do you mean?")
    }

    @Test("Provider-run ask_user (Foundation Models shape) also ends the turn on the question")
    func providerRunAskUserEndsTheTurn() async throws {
        let call = ToolCall(id: "q1", name: BuiltInTools.askUserName, arguments: ["question": "Which city?"])
        let provider = MockLLMProvider(scenes: [
            MockLLMProvider.Scene([
                .messageStart(messageId: "m"),
                .toolCallExecuted(
                    call: call,
                    result: ToolExecutionResult(output: .object(["asked": .string("Which city?")]))
                ),
                .textDelta("I need a little more detail."),
                .messageStop(.endTurn),
            ]),
        ])
        let history = InMemoryChatHistory()
        let (text, finish) = try await Self.run(Self.agent(provider, history: history), "Weather?")
        #expect(text == "I need a little more detail.Which city?")
        #expect(finish == .endTurn)
        let saved = try await history.messages(threadId: "t")
        #expect(saved.map(\.role) == [.user, .assistant, .tool, .assistant])
        #expect(saved.last?.metadata[BuiltInTools.askedQuestionKey] == .array([]))
    }

    @Test("update_plan returns the plan as numbered steps")
    func updatePlanRenders() async throws {
        let steps: JSONValue = [
            ["title": "Find flights", "status": "done"],
            ["title": "Book hotel", "status": "in_progress"],
            ["title": "Plan dinner", "status": "pending"],
        ]
        let result = try await BuiltInTools.updatePlan.invoke(["steps": steps], ToolContext())
        #expect(result == .object(["plan": .string("1. [x] Find flights\n2. [~] Book hotel\n3. [ ] Plan dinner")]))
        #expect(BuiltInTools.updatePlan.definition.effect == .readOnly)
        #expect(BuiltInTools.askUser.definition.effect == .readOnly)
    }

    @Test("Off by default: an agent without them offers the same tools as before")
    func offCostsNothing() async throws {
        let provider = MockLLMProvider(scenes: [.text("Hi.")])
        let agent = Agent(config: AgentConfig(provider: provider, tools: [ConversationFixtures.weatherTool]))
        _ = try await Self.run(agent, "Hello")
        #expect(provider.invocations.first?.tools.map(\.name) == ["simplemcp__get_weather"])
    }

    // MARK: Private

    private static func agent(_ provider: MockLLMProvider, history: InMemoryChatHistory) -> Agent {
        Agent(config: AgentConfig(
            provider: provider,
            tools: [ConversationFixtures.weatherTool] + BuiltInTools.all,
            threadId: "t",
            middleware: [HistoryMiddleware(history: history)]
        ))
    }

    private static func run(_ agent: Agent, _ text: String) async throws -> (String, FinishReason?) {
        var answer = ""
        var finish: FinishReason?
        for try await event in agent.stream(.message(.user(text))) {
            switch event {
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
