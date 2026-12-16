@testable import Halyard
import Foundation
import Testing

// MARK: - ToolInvocationPipelineTests

/// G1: every tool call, whichever side runs it, takes one path that
/// times it out, turns failures into results the model can read, bounds
/// the text and reports the call.
@Suite("Every tool call takes one pipeline")
struct ToolInvocationPipelineTests {
    // MARK: Internal

    @Test("G1e: a call missing a required argument does not run; a complete one does")
    func missingRequiredArgumentDoesNotRun() async {
        let pipeline = ToolInvocationPipeline(timeout: .seconds(1))
        let schema = JSONSchema.object(
            properties: ["city": .string(), "units": .string()],
            required: ["city"]
        )
        let ran = Counter()
        for arguments: JSONValue in [[:], ["city": ""], ["city": .null], ["units": "c"]] {
            let invocation = await pipeline.invoke(
                ToolCall(id: "c", name: "get_weather", arguments: arguments),
                inputSchema: schema
            ) {
                ran.increment()
                return .text("Clear, 20°C")
            }
            #expect(invocation.result.isError)
            #expect(invocation.text.contains("\"city\"") && invocation.text.contains("Ask the user"))
        }
        let complete = await pipeline.invoke(
            ToolCall(id: "c", name: "get_weather", arguments: ["city": "Lisbon"]),
            inputSchema: schema
        ) {
            ran.increment()
            return .text("Clear, 20°C")
        }
        #expect(!complete.result.isError)
        #expect(ran.value == 1)
    }

    @Test("G1e: arguments sent as one JSON string are read through it")
    func wrappedArgumentsAreRead() {
        let schema = JSONSchema.object(properties: ["city": .string()], required: ["city"])
        #expect(ToolFailure.missingArguments(in: ["argumentsJSON": "{\"city\":\"Dublin\"}"], schema: schema).isEmpty)
        #expect(ToolFailure.missingArguments(in: ["argumentsJSON": "{}"], schema: schema) == ["city"])
        #expect(ToolFailure.missingArguments(in: ["argumentsJSON": "{\"city\":\" \"}"], schema: schema) == ["city"])
        #expect(ToolFailure.missingArguments(in: ["argumentsJSON": "not json"], schema: schema) == ["city"])
        // A declared string field is never read as a payload.
        let declared = JSONSchema.object(properties: ["query": .string(), "city": .string()], required: ["city"])
        #expect(ToolFailure.missingArguments(in: ["query": "{\"city\":\"Dublin\"}"], schema: declared) == ["city"])
    }

    @Test("A tool that ignores cancellation still ends at the timeout")
    func timeoutDoesNotWaitOnStuckTool() async {
        let pipeline = ToolInvocationPipeline(timeout: .milliseconds(100))
        let started = ContinuousClock.now
        let invocation = await pipeline.invoke(Self.call("hub__sync")) {
            // A wait that never checks for cancellation.
            await Self.ignoringCancellation(for: 2)
            return .text("late")
        }
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .seconds(1), "Returned after \(elapsed)")
        #expect(invocation.result.isError)
        #expect(invocation.text.contains(ToolFailure.guidance))
        #expect(invocation.text.contains("timeout"))
    }

    @Test("A thrown error becomes a failed result with guidance")
    func errorBecomesFailedResult() async {
        let invocation = await ToolInvocationPipeline().invoke(Self.call("mail_search")) {
            throw Failure(message: "Authentication required")
        }

        #expect(invocation.result.isError)
        #expect(invocation.text.contains("Authentication required"))
        #expect(invocation.text.hasSuffix(ToolFailure.guidance))
    }

    @Test("JSON output is rendered; text output is passed as it is")
    func rendersOutputByKind() async {
        let pipeline = ToolInvocationPipeline()
        let json = await pipeline.invoke(Self.call("weather")) { .json(.object(["temp": .number(21)])) }
        let text = await pipeline.invoke(Self.call("weather")) { .text("Sunny, 21°C") }

        #expect(!json.result.isError)
        #expect(json.text == ToolFailure.render(json.result))
        #expect(json.text.contains("21"))
        #expect(text.text == "Sunny, 21°C")
        #expect(text.result.output == .string("Sunny, 21°C"))
    }

    @Test("Calls past the guard's limit are refused without running")
    func progressLimitRefusesCalls() async {
        let progress = RunawayGuard.Progress(maxToolCalls: 1)
        let pipeline = ToolInvocationPipeline()
        let ran = Counter()

        let first = await pipeline.invoke(Self.call("a"), progress: progress) {
            ran.increment()
            return .text("ok")
        }
        let second = await pipeline.invoke(Self.call("b"), progress: progress) {
            ran.increment()
            return .text("ok")
        }

        #expect(!first.result.isError)
        #expect(second.result.isError)
        #expect(second.text == RunawayGuard.toolCallLimitMessage)
        #expect(ran.value == 1)
    }

    @Test("Large results are bounded by the policy, but the reader's pages are not")
    func boundsByPolicyExceptReader() async {
        let policy = ToolResultPolicy(maxTokens: 200, store: InMemoryToolResultStore(), tokenCounter: Self.counter)
        let pipeline = ToolInvocationPipeline(resultPolicy: policy, readerAvailable: true)
        let large = String(repeating: "row of log output\n", count: 2000)

        let bounded = await pipeline.invoke(Self.call("search_logs")) { .text(large) }
        let page = await pipeline.invoke(Self.call(ReadToolResultTool.name)) { .text(large) }

        #expect(Self.counter.count(text: bounded.text) <= 200)
        #expect(bounded.text.hasPrefix("[search_logs returned "))
        #expect(page.text == large)
    }

    @Test("A shared allowance bounds results together")
    func boundsByAllowance() async {
        let policy = ToolResultPolicy(maxTokens: 400, store: InMemoryToolResultStore(), tokenCounter: Self.counter)
        let allowance = ToolResultAllowance(policy: policy)
        let pipeline = ToolInvocationPipeline(resultPolicy: policy, readerAvailable: true)
        let large = String(repeating: "row of log output\n", count: 2000)

        let first = await pipeline.invoke(Self.call("search_logs"), allowance: allowance) { .text(large) }
        let second = await pipeline.invoke(Self.call("search_logs"), allowance: allowance) { .text(large) }

        let total = Self.counter.count(text: first.text) + Self.counter.count(text: second.text)
        #expect(Self.counter.count(text: second.text) < Self.counter.count(text: first.text))
        #expect(total <= 400 + DefaultContextAssembler.minimumResultShare)
    }

    @Test("Every call is reported, including failed and refused ones")
    func reportsEveryCall() async {
        let seen = Names()
        let pipeline = ToolInvocationPipeline(timeout: .milliseconds(50)) { seen.append($0.call.name) }
        let progress = RunawayGuard.Progress(maxToolCalls: 3)

        _ = await pipeline.invoke(Self.call("ok"), progress: progress) { .text("fine") }
        _ = await pipeline.invoke(Self.call("throws"), progress: progress) { throw Failure(message: "no") }
        _ = await pipeline.invoke(Self.call("slow"), progress: progress) {
            try await Task.sleep(for: .seconds(5))
            return .text("late")
        }
        _ = await pipeline.invoke(Self.call("refused"), progress: progress) { .text("never") }

        #expect(seen.values == ["ok", "throws", "slow", "refused"])
    }

    // MARK: Private

    private struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { self.message }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.count
        }

        func increment() {
            self.lock.lock()
            self.count += 1
            self.lock.unlock()
        }
    }

    private final class Names: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []

        var values: [String] {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.names
        }

        func append(_ name: String) {
            self.lock.lock()
            self.names.append(name)
            self.lock.unlock()
        }
    }

    private static let counter = HeuristicTokenCounter(charactersPerTextToken: 3)

    /// Waits without ever checking for cancellation, as a tool stuck on
    /// a server that never answers would. It does not hold a thread, so
    /// other tests running alongside are not starved.
    private static func ignoringCancellation(for seconds: TimeInterval) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                continuation.resume()
            }
        }
    }

    private static func call(_ name: String) -> ToolCall {
        ToolCall(id: UUID().uuidString, name: name, arguments: .object([:]))
    }
}
