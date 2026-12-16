import Foundation
import XCTest
@testable import Halyard
@testable import HalyardTesting

final class HistoryMiddlewareTests: XCTestCase {
    func testPersistsAllMessagesOnFreshRun() async throws {
        let history = InMemoryChatHistory()
        let middleware = HistoryMiddleware(history: history)

        // Fresh thread — beforeRun finds nothing in storage, so the
        // baseline is 0; every message added during the run gets
        // persisted on afterStep.
        var state = AgentState(threadId: "t1", messages: [.user("hi")])
        state = try await middleware.beforeRun(state)
        state.messages.append(.assistant("hello"))
        state = try await middleware.afterStep(state)

        var stored = try await history.messages(threadId: "t1")
        XCTAssertEqual(stored.map(\.textContent), ["hi", "hello"])

        // Subsequent step: only the newly-appended message is persisted.
        state.messages.append(.assistant("more"))
        state = try await middleware.afterStep(state)

        stored = try await history.messages(threadId: "t1")
        XCTAssertEqual(stored.map(\.textContent), ["hi", "hello", "more"])
    }

    func testLoadsExistingHistoryAndDoesNotRepersistIt() async throws {
        let history = InMemoryChatHistory()
        try await history.append(.user("from earlier"), threadId: "t1")
        try await history.append(.assistant("from earlier reply"), threadId: "t1")

        let middleware = HistoryMiddleware(history: history)

        // State arrives with just the new user message; beforeRun should
        // prepend the persisted history for context.
        var state = AgentState(threadId: "t1", messages: [.user("new turn")])
        state = try await middleware.beforeRun(state)
        XCTAssertEqual(state.messages.map(\.textContent), [
            "from earlier",
            "from earlier reply",
            "new turn"
        ])

        state.messages.append(.assistant("new reply"))
        state = try await middleware.afterStep(state)

        let stored = try await history.messages(threadId: "t1")
        XCTAssertEqual(stored.map(\.textContent), [
            "from earlier",
            "from earlier reply",
            "new turn",
            "new reply"
        ])
    }

    func testThreadsAreTrackedIndependently() async throws {
        let history = InMemoryChatHistory()
        let middleware = HistoryMiddleware(history: history)

        var stateA = AgentState(threadId: "a")
        stateA = try await middleware.beforeRun(stateA)
        stateA.messages.append(.user("a-msg"))
        _ = try await middleware.afterStep(stateA)

        var stateB = AgentState(threadId: "b")
        stateB = try await middleware.beforeRun(stateB)
        stateB.messages.append(.user("b-msg"))
        _ = try await middleware.afterStep(stateB)

        let aStored = try await history.messages(threadId: "a")
        let bStored = try await history.messages(threadId: "b")
        XCTAssertEqual(aStored.map(\.textContent), ["a-msg"])
        XCTAssertEqual(bStored.map(\.textContent), ["b-msg"])
    }

    func testMiddlewareWiresIntoAgentLoop() async throws {
        let history = InMemoryChatHistory()
        let provider = MockLLMProvider(scenes: [.text("Hello!")])
        let agent = Agent(config: AgentConfig(
            provider: provider,
            threadId: "demo",
            middleware: [HistoryMiddleware(history: history)]
        ))

        for try await _ in agent.stream(.message(.user("Hi"))) { }

        let stored = try await history.messages(threadId: "demo")
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(stored[0].role, .user)
        XCTAssertEqual(stored[0].textContent, "Hi")
        XCTAssertEqual(stored[1].role, .assistant)
        XCTAssertEqual(stored[1].textContent, "Hello!")
    }
}

// MARK: - Reshaped state (R1)

/// The other middleware rewrite `state.messages` between `beforeRun`
/// and `afterStep`. These drive `HistoryMiddleware` directly through
/// each kind of rewrite.
final class HistoryMiddlewareReshapeTests: XCTestCase {
    func testWindowTrimmingLoadedTurnsDoesNotLoseNewOnes() async throws {
        let history = InMemoryChatHistory()
        for index in 1...6 {
            try await history.append(.user("old \(index)"), threadId: "t")
        }
        let middleware = HistoryMiddleware(history: history)
        var state = try await middleware.beforeRun(AgentState(threadId: "t", messages: [.user("new")]))
        // A one-message window keeps only the new input.
        state.messages = Array(state.messages.suffix(1))
        state.messages.append(.assistant("reply"))
        _ = try await middleware.afterStep(state)

        let stored = try await history.messages(threadId: "t").map(\.textContent)
        XCTAssertEqual(stored.suffix(2), ["new", "reply"])
        XCTAssertEqual(stored.count, 8)
    }

    func testInputTrimmedBeforeFirstStepIsStillSaved() async throws {
        let history = InMemoryChatHistory()
        try await history.append(.user("old"), threadId: "t")
        let middleware = HistoryMiddleware(history: history)
        var state = try await middleware.beforeRun(AgentState(threadId: "t", messages: [.user("new")]))
        // Summarization that keeps nothing verbatim folds the input in.
        state.messages = [.system("Earlier conversation summary:\nold, new")]
        state.messages.append(.assistant("reply"))
        _ = try await middleware.afterStep(state)

        let stored = try await history.messages(threadId: "t").map(\.textContent)
        XCTAssertEqual(stored, ["old", "new", "reply"])
    }

    func testInjectedSystemMessagesAreNotSaved() async throws {
        let history = InMemoryChatHistory()
        let middleware = HistoryMiddleware(history: history)
        let input = Message.user("plan dinner")
        var state = try await middleware.beforeRun(AgentState(threadId: "t", messages: [input]))
        // Recall inserts before the latest user message; a summary goes on top.
        state.messages.insert(.system("## Memories\n- vegetarian"), at: 0)
        state.messages.insert(.system("Earlier conversation summary:\n..."), at: 0)
        state.messages.append(.assistant("", toolCalls: [ToolCall(id: "c1", name: "recipes", arguments: [:])]))
        state = try await middleware.afterStep(state)
        state.messages.append(.tool(callId: "c1", text: "lentil curry"))
        state.messages.append(.assistant("Try a lentil curry."))
        _ = try await middleware.afterStep(state)

        let stored = try await history.messages(threadId: "t")
        XCTAssertEqual(stored.map(\.role), [.user, .assistant, .tool, .assistant])
    }

    func testMessagesSavedEarlierInTheRunAreNotSavedAgainAfterTrimming() async throws {
        let history = InMemoryChatHistory()
        let middleware = HistoryMiddleware(history: history)
        var state = try await middleware.beforeRun(AgentState(threadId: "t", messages: [.user("go")]))
        state.messages.append(.assistant("", toolCalls: [ToolCall(id: "c1", name: "a", arguments: [:])]))
        state.messages.append(.tool(callId: "c1", text: "a done"))
        state = try await middleware.afterStep(state)
        // Next step's window drops everything but the last message.
        state.messages = Array(state.messages.suffix(1))
        state.messages.append(.assistant("done"))
        _ = try await middleware.afterStep(state)

        let stored = try await history.messages(threadId: "t").map(\.role)
        XCTAssertEqual(stored, [.user, .assistant, .tool, .assistant])
    }

    func testInputThatIsASystemMessageIsSaved() async throws {
        let history = InMemoryChatHistory()
        let middleware = HistoryMiddleware(history: history)
        var state = try await middleware.beforeRun(AgentState(
            threadId: "t",
            messages: [.system("user switched to metric units"), .user("how far is 5 miles?")]
        ))
        state.messages.append(.assistant("8 km"))
        _ = try await middleware.afterStep(state)

        let stored = try await history.messages(threadId: "t").map(\.role)
        XCTAssertEqual(stored, [.system, .user, .assistant])
    }
}
