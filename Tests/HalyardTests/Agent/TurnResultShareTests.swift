@testable import Halyard
import Foundation
import Testing

// MARK: - TurnResultShareTests

/// S13c: the tool results one turn fetched share the result share
/// between them, so a turn that gathers four digests costs one share,
/// not four, in its own answer and in every request after it.
@Suite("A turn's tool results fit the result share together")
struct TurnResultShareTests {
    // MARK: Internal

    // MARK: Shares

    @Test("Small results keep their cost; larger ones split what is left")
    func waterFillingGivesLeftoverToLargerResults() {
        let shares = DefaultContextAssembler.shares(of: [100, 900, 900], within: 749, floor: 160)
        #expect(shares == [100, 324, 324])
    }

    @Test("Results that fit together are left alone")
    func sharesEqualCostsWhenEverythingFits() {
        let shares = DefaultContextAssembler.shares(of: [100, 200], within: 749, floor: 160)
        #expect(shares == [100, 200])
    }

    @Test("No share drops below the floor, however crowded the turn")
    func sharesNeverDropBelowFloor() {
        let shares = DefaultContextAssembler.shares(of: Array(repeating: 500, count: 20), within: 749, floor: 160)
        #expect(shares.allSatisfy { $0 == 160 })
    }

    // MARK: Digest shrink

    @Test("A shrunk digest keeps its header, its reference and a consistent offset")
    func shrinkKeepsFrameAndMovesOffset() async throws {
        let text = Self.rows(2000)
        let digest = await ToolResultPolicy(maxTokens: 749, store: InMemoryToolResultStore(), tokenCounter: Self.counter)
            .bound(text, toolName: "search_logs", readerAvailable: true)

        let shrunk = try #require(ToolResultDigest.shrink(digest, to: 200, tokenCounter: Self.counter))

        #expect(Self.counter.count(text: shrunk) <= 200)
        #expect(shrunk.hasPrefix("[search_logs returned "))
        #expect(shrunk.contains("Only the start is shown here.]\n"))
        #expect(Self.reference(in: shrunk) == Self.reference(in: digest))
        let opening = try #require(Self.opening(of: shrunk))
        #expect(text.hasPrefix(opening), "The opening is still the start of the result")
        #expect(shrunk.contains("offset \(opening.count);"), "Reading on starts where the opening stops")
        #expect(shrunk.contains("Showing characters 0–"))
        #expect(!shrunk.contains("offset \(Self.opening(of: digest)?.count ?? -1);"))
    }

    @Test("Text that is not a digest is not treated as one")
    func shrinkIgnoresOtherText() {
        #expect(ToolResultDigest.shrink("plain result", to: 10, tokenCounter: Self.counter) == nil)
    }

    // MARK: Assembler

    @Test("Four digests from one turn fit the share together")
    func turnsDigestsFitTogether() async {
        let budget = ContextBudget(total: 4096, reservedForOutput: 768)
        let policy = ToolResultPolicy(maxTokens: budget.toolResultTokenLimit, store: InMemoryToolResultStore(), tokenCounter: Self.counter)
        var messages: [Message] = [.user("Compare the quarters and the logs")]
        var calls: [ToolCall] = []
        var results: [Message] = []
        for index in 0..<4 {
            let id = "t1c\(index)"
            calls.append(ToolCall(id: id, name: "export_\(index)", arguments: .object([:])))
            let digest = await policy.bound(Self.rows(1500 + index), toolName: "export_\(index)", readerAvailable: true)
            results.append(.tool(callId: id, text: digest))
        }
        messages.append(.assistant("", toolCalls: calls))
        messages += results
        let assembler = DefaultContextAssembler(tokenCounter: Self.counter)

        let assembled = await assembler.assemble(
            systemPrompt: nil,
            tools: [],
            state: AgentState(messages: messages),
            budget: budget
        )

        let tools = assembled.messages.filter { $0.role == .tool }
        let total = tools.reduce(0) { $0 + Self.counter.count(text: $1.textContent) }
        #expect(tools.count == 4)
        #expect(total <= budget.toolResultTokenLimit)
        #expect(tools.map(\.toolCallId) == ["t1c0", "t1c1", "t1c2", "t1c3"])
        #expect(tools.allSatisfy { $0.textContent.contains("call read_tool_result with id") })
        #expect(assembled.allocation.toolResultsTruncated == 4)
    }

    @Test("More results than the share holds at the floor: the oldest become notes")
    func crowdedTurnLeavesOldestAsNotes() async {
        let budget = ContextBudget(total: 4096, reservedForOutput: 768)
        let policy = ToolResultPolicy(maxTokens: budget.toolResultTokenLimit, store: InMemoryToolResultStore(), tokenCounter: Self.counter)
        var calls: [ToolCall] = []
        var results: [Message] = []
        for index in 0..<8 {
            let id = "t1c\(index)"
            calls.append(ToolCall(id: id, name: "logs_\(index)", arguments: .object([:])))
            let digest = await policy.bound(Self.rows(1500 + index), toolName: "logs_\(index)", readerAvailable: true)
            results.append(.tool(callId: id, text: digest))
        }
        let messages: [Message] = [.user("Fetch eight logs"), .assistant("", toolCalls: calls)] + results
        let assembler = DefaultContextAssembler(tokenCounter: Self.counter)

        let assembled = await assembler.assemble(
            systemPrompt: nil,
            tools: [],
            state: AgentState(messages: messages),
            budget: budget
        )

        let tools = assembled.messages.filter { $0.role == .tool }
        let total = tools.reduce(0) { $0 + Self.counter.count(text: $1.textContent) }
        let notes = tools.filter { $0.textContent.contains("left out to fit the window") }
        #expect(tools.count == 8, "Every call keeps its result slot")
        #expect(total <= budget.toolResultTokenLimit)
        #expect(!notes.isEmpty)
        #expect(notes.map(\.toolCallId) == tools.prefix(notes.count).map(\.toolCallId), "The oldest go first")
        #expect(notes.first?.textContent.hasPrefix("(logs_0's result") == true)
        #expect(notes.allSatisfy { $0.textContent.contains("saved as result-") })
        #expect(tools.last?.textContent.contains("Only the start is shown here.") == true)
    }

    @Test("Results from different turns each get the whole share")
    func separateTurnsDoNotShare() async {
        let budget = ContextBudget(total: 4096, reservedForOutput: 768)
        let result = String(repeating: "a", count: 3 * 600)
        let messages: [Message] = [
            .user("first"),
            .assistant("", toolCalls: [ToolCall(id: "t1c0", name: "read", arguments: .object([:]))]),
            .tool(callId: "t1c0", text: result),
            .assistant("answer one"),
            .user("second"),
            .assistant("", toolCalls: [ToolCall(id: "t2c0", name: "read", arguments: .object([:]))]),
            .tool(callId: "t2c0", text: result),
        ]
        let assembler = DefaultContextAssembler(tokenCounter: Self.counter)

        let assembled = await assembler.assemble(
            systemPrompt: nil,
            tools: [],
            state: AgentState(messages: messages),
            budget: budget
        )

        #expect(assembled.allocation.toolResultsTruncated == 0)
        #expect(assembled.messages.filter { $0.role == .tool }.allSatisfy { $0.textContent == result })
    }

    @Test("A crowded turn's plain results are cut visibly and keep their metadata")
    func plainResultsAreCutWithMarker() async {
        let budget = ContextBudget(total: 4096, reservedForOutput: 768)
        let body = String(repeating: "word ", count: 600)
        let messages: [Message] = [
            .user("go"),
            .assistant("", toolCalls: [
                ToolCall(id: "a", name: "x", arguments: .object([:])),
                ToolCall(id: "b", name: "y", arguments: .object([:])),
            ]),
            .tool(callId: "a", text: body, metadata: ["source": .string("x")]),
            .tool(callId: "b", text: body),
        ]
        let assembler = DefaultContextAssembler(tokenCounter: Self.counter)

        let assembled = await assembler.assemble(
            systemPrompt: nil,
            tools: [],
            state: AgentState(messages: messages),
            budget: budget
        )

        let tools = assembled.messages.filter { $0.role == .tool }
        let total = tools.reduce(0) { $0 + Self.counter.count(text: $1.textContent) }
        #expect(total <= budget.toolResultTokenLimit)
        #expect(tools.allSatisfy { $0.textContent.contains("truncated") })
        #expect(tools.first?.metadata["source"] == .string("x"))
    }

    // MARK: Provider-run results

    @Test("One attempt's results split the share: later ones get what is left")
    func allowanceSplitsTheShare() async {
        let policy = ToolResultPolicy(maxTokens: 749, store: InMemoryToolResultStore(), tokenCounter: Self.counter)
        let allowance = ToolResultAllowance(policy: policy)

        let first = await allowance.bound(Self.rows(1500), toolName: "export_q1", readerAvailable: true)
        let second = await allowance.bound(Self.rows(1600), toolName: "export_q2", readerAvailable: true)
        let third = await allowance.bound(Self.rows(1700), toolName: "search_logs", readerAvailable: true)

        let costs = [first, second, third].map { Self.counter.count(text: $0) }
        #expect(costs[0] <= 749)
        #expect(costs[0] + costs[1] <= 749 + DefaultContextAssembler.minimumResultShare)
        #expect(costs[2] <= DefaultContextAssembler.minimumResultShare, "Past the share each result gets the floor")
        #expect([first, second, third].allSatisfy { $0.contains("call read_tool_result with id") })
        #expect(allowance.tokensLeft == 0)
    }

    @Test("Small results pass whole and only use what they cost")
    func allowanceChargesSmallResults() async {
        let policy = ToolResultPolicy(maxTokens: 749, store: InMemoryToolResultStore(), tokenCounter: Self.counter)
        let allowance = ToolResultAllowance(policy: policy)
        let small = #"{"temperature":21,"city":"Dublin"}"#

        let bounded = await allowance.bound(small, toolName: "get_weather", readerAvailable: true)

        #expect(bounded == small)
        #expect(allowance.tokensLeft == 749 - Self.counter.count(text: small))
    }

    @Test("An unbounded policy leaves results alone")
    func unboundedAllowancePassesThrough() async {
        let allowance = ToolResultAllowance(policy: .unbounded)
        let text = Self.rows(500)
        #expect(await allowance.bound(text, toolName: "a", readerAvailable: true) == text)
    }

    // MARK: Private

    private static let counter = HeuristicTokenCounter(charactersPerTextToken: 3)

    private static func rows(_ count: Int) -> String {
        let items = (0..<count).map { #"{"id":\#($0),"level":"info","message":"request handled"}"# }
        return "[" + items.joined(separator: ",") + "]"
    }

    private static func reference(in digest: String) -> String? {
        guard let start = digest.range(of: "id \"result-") else {
            return nil
        }
        let rest = digest[start.upperBound...]
        return rest.prefix { $0 != "\"" }.description
    }

    private static func opening(of digest: String) -> String? {
        guard let header = digest.range(of: " Only the start is shown here.]\n"),
              let footer = digest.range(of: "\n[Showing characters 0–", options: .backwards) else {
            return nil
        }
        return String(digest[header.upperBound..<footer.lowerBound])
    }
}
