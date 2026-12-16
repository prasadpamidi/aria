import Foundation
import XCTest
@testable import Halyard
import HalyardTesting

// MARK: - ToolResultPolicyTests

/// Large tool results become a bounded digest, and the whole result
/// stays readable by reference.
final class ToolResultPolicyTests: XCTestCase {
    // MARK: - Policy

    func testSmallResultPassesThroughUntouched() async {
        let store = InMemoryToolResultStore()
        let policy = ToolResultPolicy(maxTokens: 200, store: store)
        let text = #"{"temperature":21,"city":"Dublin"}"#

        let bounded = await policy.bound(text, toolName: "get_weather", readerAvailable: true)

        XCTAssertEqual(bounded, text)
    }

    func testLargeResultBecomesDigestWithinBudget() async {
        let store = InMemoryToolResultStore()
        let policy = ToolResultPolicy(maxTokens: 300, store: store)
        let text = Self.rows(2000)

        let digest = await policy.bound(text, toolName: "search_logs", readerAvailable: true)

        XCTAssertLessThanOrEqual(policy.tokenCounter.count(text: digest), 300)
        XCTAssertTrue(digest.hasPrefix("[search_logs returned "), digest)
        XCTAssertTrue(digest.contains("a JSON array of 2,000 items with keys id, level, message"), digest)
        XCTAssertTrue(digest.contains(#"{"id":0,"#), "The digest opens with the result itself")
        XCTAssertTrue(digest.contains("call read_tool_result with id \"result-"), digest)
    }

    func testDigestKeepsWholeResultReadable() async throws {
        let store = InMemoryToolResultStore()
        let policy = ToolResultPolicy(maxTokens: 300, store: store)
        let text = Self.rows(2000)

        let digest = await policy.bound(text, toolName: "search_logs", readerAvailable: true)

        let id = try XCTUnwrap(Self.reference(in: digest))
        let saved = await store.text(id: id)
        XCTAssertEqual(saved, text, "The stored copy is the exact original")
    }

    func testSameResultGetsSameReference() async {
        let policy = ToolResultPolicy(maxTokens: 300, store: InMemoryToolResultStore())
        let text = Self.rows(500)

        let first = await policy.bound(text, toolName: "a", readerAvailable: true)
        let second = await policy.bound(text, toolName: "a", readerAvailable: true)

        XCTAssertEqual(first, second, "A provider and the agent digesting one result must agree")
    }

    func testWithoutReaderDigestDoesNotOfferIt() async {
        let policy = ToolResultPolicy(maxTokens: 300, store: InMemoryToolResultStore())

        let digest = await policy.bound(Self.rows(2000), toolName: "search_logs", readerAvailable: false)

        XCTAssertFalse(digest.contains("read_tool_result"), digest)
        XCTAssertTrue(digest.contains("The rest is not shown"), digest)
    }

    func testJSONStringResultIsDigestedAsItsText() async throws {
        let store = InMemoryToolResultStore()
        let policy = ToolResultPolicy(maxTokens: 200, store: store)
        let log = (0..<500).map { "line \($0): request served" }.joined(separator: "\n")
        let literal = try XCTUnwrap(String(data: JSONValue.string(log).canonicalData(), encoding: .utf8))

        let digest = await policy.bound(literal, toolName: "tail_log", readerAvailable: true)

        XCTAssertTrue(digest.contains("in 500 lines"), digest)
        XCTAssertTrue(digest.contains("line 0: request served\nline 1"), "Lines stay lines, not escapes")
        let saved = try await store.text(id: XCTUnwrap(Self.reference(in: digest)))
        XCTAssertEqual(saved, log)
    }

    func testStoreForgetsOldestWhenFull() async {
        let store = InMemoryToolResultStore(capacityCharacters: 10)
        await store.save("aaaaaa", id: "a")
        await store.save("bbbbbb", id: "b")

        let first = await store.text(id: "a")
        let second = await store.text(id: "b")
        XCTAssertNil(first)
        XCTAssertEqual(second, "bbbbbb")
    }

    // MARK: - Reader

    func testReaderPagesThroughToTheEnd() async throws {
        let store = InMemoryToolResultStore()
        let text = Self.rows(300)
        await store.save(text, id: "r")
        let reader = ReadToolResultTool(store: store, pageTokens: 200)

        var offset: Int? = 0
        var rebuilt = ""
        var pages = 0
        while let start = offset {
            let page = try await reader.call(.init(id: "r", offset: start), context: ToolContext())
            XCTAssertEqual(page.offset, start)
            rebuilt += page.text
            offset = page.nextOffset
            pages += 1
            XCTAssertLessThan(pages, 1000)
        }
        XCTAssertEqual(rebuilt, text)
        XCTAssertGreaterThan(pages, 1)
    }

    func testReaderFindsLines() async throws {
        let store = InMemoryToolResultStore()
        let log = (0..<1000).map { $0 == 637 ? "line \($0): ERROR disk full" : "line \($0): ok" }
            .joined(separator: "\n")
        await store.save(log, id: "log")
        let reader = ReadToolResultTool(store: store)

        let page = try await reader.call(.init(id: "log", find: "error"), context: ToolContext())

        XCTAssertTrue(page.text.contains("line 637: ERROR disk full"), page.text)
        XCTAssertEqual(page.text.components(separatedBy: "\n").count, 1)
    }

    func testReaderReportsMissingResult() async {
        let reader = ReadToolResultTool(store: InMemoryToolResultStore())
        do {
            _ = try await reader.call(.init(id: "gone"), context: ToolContext())
            XCTFail("Expected notFound")
        } catch {
            XCTAssertTrue(String(describing: error).contains("call the original tool again"))
        }
    }

    // MARK: - Agent

    /// With an assembler, the result enters state already digested, so
    /// what history saves and what later turns load is the digest.
    func testAgentWithAssemblerDigestsResult() async throws {
        let payload = Self.rows(3000)
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "search_logs", arguments: .object([:])),
            .text("done"),
        ])
        let budget = ContextBudget(total: 4096, reservedForOutput: 768)
        let capture = Capture()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [Self.tool(returning: payload)],
            middleware: [capture],
            contextAssembler: DefaultContextAssembler(),
            contextBudget: budget
        ))

        let state = try await Self.run(agent, capture)

        let result = try XCTUnwrap(state.messages.first { $0.role == .tool })
        XCTAssertLessThanOrEqual(
            HeuristicTokenCounter(charactersPerTextToken: 3).count(text: result.textContent),
            budget.toolResultTokenLimit
        )
        XCTAssertTrue(result.textContent.hasPrefix("[search_logs returned"))
        // No reader registered, so the footer doesn't name the copy;
        // it is still saved under the content's reference.
        let saved = await InMemoryToolResultStore.shared.text(id: ToolResultDigest.reference(for: payload))
        XCTAssertEqual(saved, payload)
        let sent = try XCTUnwrap(provider.invocations.last?.messages.first { $0.role == .tool })
        XCTAssertEqual(sent.textContent, result.textContent, "The model reads the digest uncut")
    }

    /// No assembler, no budget to derive from: unchanged behaviour.
    func testAgentWithoutAssemblerKeepsResultWhole() async throws {
        let payload = Self.rows(3000)
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "search_logs", arguments: .object([:])),
            .text("done"),
        ])
        let capture = Capture()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [Self.tool(returning: payload)],
            middleware: [capture]
        ))

        let state = try await Self.run(agent, capture)

        let result = try XCTUnwrap(state.messages.first { $0.role == .tool })
        let whole = try XCTUnwrap(Self.canonical(payload))
        XCTAssertEqual(result.textContent, whole)
    }

    /// Results a provider ran itself (FoundationModels) are digested too.
    func testAgentDigestsProviderExecutedResult() async throws {
        let payload = Self.rows(3000)
        let call = ToolCall(id: "fm1", name: "search_logs", arguments: .object([:]))
        let provider = MockLLMProvider(scenes: [
            MockLLMProvider.Scene([
                .messageStart(messageId: "m"),
                .toolCallExecuted(
                    call: call,
                    result: ToolExecutionResult(output: .string(payload), isError: false, duration: .zero)
                ),
                .textDelta("done"),
                .messageStop(.endTurn),
            ]),
        ])
        let capture = Capture()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [Self.tool(returning: payload)],
            middleware: [capture],
            toolResultPolicy: ToolResultPolicy(maxTokens: 400, store: InMemoryToolResultStore())
        ))

        let state = try await Self.run(agent, capture)

        let result = try XCTUnwrap(state.messages.first { $0.role == .tool })
        XCTAssertTrue(result.textContent.hasPrefix("[search_logs returned"))
        XCTAssertLessThanOrEqual(HeuristicTokenCounter(charactersPerTextToken: 3).count(text: result.textContent), 400)
    }

    /// The footer offers the reader only when the agent has it, and the
    /// reader's own pages are never digested again.
    func testAgentOffersReaderWhenRegistered() async throws {
        let store = InMemoryToolResultStore()
        let payload = Self.rows(3000)
        let provider = MockLLMProvider(scenes: [
            .toolCall(id: "c1", name: "search_logs", arguments: .object([:])),
            .text("done"),
        ])
        let capture = Capture()
        let agent = Agent(config: AgentConfig(
            provider: provider,
            tools: [Self.tool(returning: payload), AnyTool(ReadToolResultTool(store: store, pageTokens: 5000))],
            middleware: [capture],
            toolResultPolicy: ToolResultPolicy(maxTokens: 400, store: store)
        ))

        let state = try await Self.run(agent, capture)

        let result = try XCTUnwrap(state.messages.first { $0.role == .tool })
        XCTAssertTrue(result.textContent.contains("call read_tool_result"), result.textContent)
    }

    func testWindowKeepsDigestedResultForFollowUp() throws {
        let digest = String(repeating: "x", count: 2000)
        let messages: [Message] = [
            .user("search"),
            .assistant("", toolCalls: [ToolCall(id: "c", name: "s", arguments: .object([:]))]),
            .tool(callId: "c", text: digest),
            .assistant("found it"),
            .user("what was in it?"),
        ]
        let kept = HistoryWindowMiddleware.window(
            messages: messages,
            maxTurns: 16,
            maxTokens: 4000,
            tokenCounter: { max(1, $0.textContent.count / 4) }
        )
        XCTAssertTrue(kept.contains { $0.role == .tool })
    }

    // MARK: - Helpers

    /// Keeps the state the run ended with.
    private final class Capture: AgentMiddleware, @unchecked Sendable {
        var state: AgentState?

        func afterRun(_ state: AgentState, finalEvent _: AgentEvent) async throws -> AgentState {
            self.state = state
            return state
        }
    }

    private static func run(_ agent: Agent, _ capture: Capture) async throws -> AgentState {
        for try await _ in agent.stream(.message(.user("find errors"))) {}
        return try XCTUnwrap(capture.state)
    }

    private static func rows(_ count: Int) -> String {
        let rows = (0..<count).map { index in
            #"{"id":\#(index),"level":"info","message":"request \#(index) served in 12 ms"}"#
        }
        return "[" + rows.joined(separator: ",") + "]"
    }

    private static func canonical(_ text: String) -> String? {
        try? String(data: JSONValue.string(text).canonicalData(), encoding: .utf8)
    }

    private static func reference(in digest: String) -> String? {
        guard let range = digest.range(of: #"result-[0-9a-f]+"#, options: .regularExpression) else {
            return nil
        }
        return String(digest[range])
    }

    private static func tool(returning payload: String) -> AnyTool {
        AnyTool(
            definition: ToolDefinition(
                name: "search_logs",
                description: "Search the logs.",
                inputSchema: .object(properties: [:], required: [])
            ),
            invoke: { _, _ in .string(payload) }
        )
    }
}
