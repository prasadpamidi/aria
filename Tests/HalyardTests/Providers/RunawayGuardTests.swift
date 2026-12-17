import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - RunawayGuardTests

/// S15b: a model call that goes silent, or overflows before showing
/// anything, is sent again, then sent with no tools. One whose own tools
/// have run is never sent again, but when it then stalls, loops or
/// overflows it is answered from their results. Text on screen stands.
@Suite("RunawayGuard")
struct RunawayGuardTests {
    // MARK: Internal

    @Test("an overflow before any output is sent again")
    func overflowRetries() async throws {
        let attempts = AttemptLog()
        let retries = AttemptLog()
        let stream = RunawayGuard().stream(
            onRetry: { retries.add("\($0.abandoned)/\($0.reason.rawValue)") },
            attempt: { attempt, _ in
                attempts.add("\(attempt)")
                return attempts.count == 1 ? Self.overflow() : Self.answer("hello")
            }
        )
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "hello")
        #expect(attempts.entries == ["withTools(retry: 0)", "withTools(retry: 1, compacted)"])
        #expect(retries.entries == ["withTools(retry: 0)/overflowBeforeProgress"])
    }

    @Test("a silent attempt whose stream ignores cancellation is left behind, not waited out")
    func abandonsStreamThatIgnoresCancellation() async throws {
        let attempts = AttemptLog()
        let runawayGuard = RunawayGuard(silenceLimit: .milliseconds(50))
        let clock = ContinuousClock()
        let started = clock.now
        let stream = runawayGuard.stream { _, _ in
            attempts.add("attempt")
            if attempts.count == 1 {
                // Prefill that ignores cancellation for 5 s, then a
                // reply that must never show.
                return AsyncThrowingStream(unfolding: {
                    await Task.detached { try? await Task.sleep(for: .seconds(5)) }.value
                    return ProviderEvent.textDelta("late")
                })
            }
            return Self.answer("ok")
        }
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "ok")
        #expect(clock.now - started < .seconds(4))
    }

    @Test("every attempt is reported: how it ended and when it first showed progress")
    func reportsAttempts() async throws {
        let reports = ReportLog()
        let runawayGuard = RunawayGuard(silenceLimit: .milliseconds(50), report: { reports.add($0) })
        let attempts = AttemptLog()
        let stream = runawayGuard.stream { _, _ in
            attempts.add("attempt")
            return attempts.count == 1 ? Self.silent() : (attempts.count == 2 ? Self.overflow() : Self.answer("ok"))
        }
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "ok")
        let outcomes = reports.entries.map(\.outcome)
        #expect(outcomes == [.stopped(.silentBeforeProgress), .stopped(.overflowBeforeProgress), .committed(by: "text")])
        #expect(reports.entries.map(\.attempt) == [.withTools(retry: 0), .withTools(retry: 1), .withoutTools(compacted: true)])
        #expect(reports.entries[0].elapsed >= .milliseconds(50))
        #expect(reports.entries[2].firstProgress != nil)
    }

    @Test("a tool the provider ran, then silence: answered from its result, never resent")
    func stallAfterToolAnswersFromResults() async throws {
        let attempts = AttemptLog()
        let retries = AttemptLog()
        // Long enough that the scripted stream's first event arrives
        // within it even when the test runner is saturated; the stall
        // after the tool still trips it.
        let runawayGuard = RunawayGuard(silenceLimit: .milliseconds(400))
        let stream = runawayGuard.stream(
            onRetry: { retries.add($0.reason.rawValue) },
            attempt: { attempt, _ in
                attempts.add("\(attempt)")
                if case let .answerFromResults(calls) = attempt {
                    return Self.answer("from \(calls.count) result")
                }
                return Self.toolThenSilence()
            }
        )
        let (events, error) = await Self.drainEvents(stream)
        let text = events.map { if case let .textDelta(chunk) = $0 { chunk } else { "" } }.joined()
        #expect(error == nil)
        #expect(text == "from 1 result")
        #expect(attempts.entries == ["withTools(retry: 0)", "answerFromResults(1 results)"])
        #expect(retries.entries == ["stalledAfterTools"])
        #expect(events.contains { if case .toolCallExecuted = $0 { true } else { false } })
    }

    @Test("a tool the provider ran, then an overflow: answered from its result")
    func overflowAfterToolAnswersFromResults() async throws {
        let retries = AttemptLog()
        let stream = RunawayGuard().stream(
            onRetry: { retries.add($0.reason.rawValue) },
            attempt: { attempt, _ in
                if case .answerFromResults = attempt {
                    return Self.answer("recovered")
                }
                return AsyncThrowingStream { continuation in
                    continuation.yield(.toolCallExecuted(call: Self.call, result: Self.result))
                    continuation.finish(throwing: Self.overflowError)
                }
            }
        )
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "recovered")
        #expect(retries.entries == ["overflowAfterTools"])
    }

    @Test("past the tool call limit, tools refuse and the turn is answered from results")
    func toolCallLimit() async throws {
        let refused = AttemptLog()
        let retries = AttemptLog()
        // A silence limit far above the 20 ms between calls, so a loaded
        // simulator cannot stall the attempt before the limit trips.
        let runawayGuard = RunawayGuard(silenceLimit: .seconds(2), maxToolCalls: 3)
        let stream = runawayGuard.stream(
            onRetry: { retries.add($0.reason.rawValue) },
            attempt: { attempt, progress in
                if case .answerFromResults = attempt {
                    return Self.answer("done")
                }
                return AsyncThrowingStream { continuation in
                    let task = Task {
                        for _ in 0..<20 {
                            if progress.mark() {
                                progress.markFinished()
                                continuation.yield(.toolCallExecuted(call: Self.call, result: Self.result))
                            } else {
                                refused.add("refused")
                            }
                            try? await Task.sleep(for: .milliseconds(20))
                        }
                        continuation.finish(throwing: Self.overflowError)
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
        )
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "done")
        #expect(retries.entries == ["tooManyToolCalls"])
        #expect(refused.count >= 1)
    }

    @Test("every tool failed before any text: stopped, then answered with the failure and the rest")
    func failedToolsAnswerTheRest() async throws {
        let attempts = AttemptLog()
        let retries = AttemptLog()
        let failure = ToolExecutionResult(
            output: .object(["error": .string("networkFailure(\"The request timed out.\")")]),
            isError: true
        )
        let stream = RunawayGuard(silenceLimit: .seconds(5)).stream(
            onRetry: { retries.add($0.reason.rawValue) },
            attempt: { attempt, progress in
                attempts.add("\(attempt)")
                if case let .answerFromResults(calls) = attempt {
                    let note = RunawayGuard.answerMessages([.user("Plan a trip")], from: calls).last?.textContent ?? ""
                    return Self.answer(note.contains("failed") && note.contains("timed out") ? "plan" : "wrong note")
                }
                return AsyncThrowingStream { continuation in
                    let task = Task {
                        // As FoundationModels runs it: the tool runs and
                        // throws (no toolCallExecuted), then the model
                        // would write a reply that must not show.
                        if progress.mark() {
                            progress.noteResult(Self.call, result: failure)
                            progress.markFinished()
                        }
                        try? await Task.sleep(for: .milliseconds(20))
                        continuation.yield(.textDelta("Would you like help with something else?"))
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
        )
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "plan")
        #expect(attempts.entries == ["withTools(retry: 0)", "answerFromResults(1 results)"])
        #expect(retries.entries == ["toolsFailed"])
    }

    @Test("a failed tool next to one that worked leaves the attempt alone")
    func oneToolWorkedStands() async throws {
        let retries = AttemptLog()
        let failure = ToolExecutionResult(output: .object(["error": .string("503")]), isError: true)
        let stream = RunawayGuard(silenceLimit: .seconds(5)).stream(
            onRetry: { retries.add($0.reason.rawValue) },
            attempt: { _, progress in
                AsyncThrowingStream { continuation in
                    let task = Task {
                        if progress.mark() {
                            progress.noteResult(Self.call, result: Self.result)
                            progress.markFinished()
                        }
                        if progress.mark() {
                            progress.noteResult(Self.call, result: failure)
                            progress.markFinished()
                        }
                        continuation.yield(.textDelta("3 issues; the other lookup failed."))
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
        )
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "3 issues; the other lookup failed.")
        #expect(retries.entries.isEmpty)
    }

    @Test("with answersAfterFailedTools off, a failed tool's reply stands")
    func failedToolsOff() async throws {
        let failure = ToolExecutionResult(output: .object(["error": .string("503")]), isError: true)
        let stream = RunawayGuard(silenceLimit: .seconds(5), answersAfterFailedTools: false).stream { _, progress in
            AsyncThrowingStream { continuation in
                let task = Task {
                    if progress.mark() {
                        progress.noteResult(Self.call, result: failure)
                            progress.markFinished()
                    }
                    continuation.yield(.textDelta("It failed."))
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "It failed.")
    }

    @Test("answer messages after failures ask for the failure, then the rest, with no question")
    func failedToolsNote() {
        let failure = ToolExecutionResult(output: .object(["error": .string("timed out")]), isError: true)
        let note = RunawayGuard.answerMessages(
            [.user("Plan a trip")],
            from: [RunawayGuard.ExecutedCall(call: Self.call, result: failure)]
        ).last?.textContent ?? ""
        #expect(note.contains("lookup"))
        #expect(note.contains("timed out"))
        #expect(note.contains("Never state or guess what the failed call would have returned"))
        #expect(note.contains("do the rest in full"))
        #expect(note.contains("without asking whether I want it"))
        #expect(note.contains("stop after the first sentence"))
    }

    @Test("answer messages carry the results as text, after the conversation")
    func answerMessages() {
        let messages = RunawayGuard.answerMessages(
            [.user("Find the login crash issues")],
            from: [RunawayGuard.ExecutedCall(call: Self.call, result: Self.result)]
        )
        #expect(messages.count == 2)
        #expect(messages.last?.role == .user)
        #expect(messages.last?.textContent.contains("lookup: 3 issues found") == true)
    }

    @Test("answer messages fit their budget and list a repeated call once")
    func answerMessagesFit() {
        let page = ToolExecutionResult(output: .string(String(repeating: "row ", count: 5000)))
        let calls = (0..<8).map { index in
            RunawayGuard.ExecutedCall(
                call: ToolCall(id: "c\(index)", name: "read_tool_result", arguments: .object(["offset": .integer(Int64(index % 2))])),
                result: page
            )
        }
        let note = RunawayGuard.answerMessages([.user("Summarise the export")], from: calls).last?.textContent ?? ""
        #expect(note.count < 3200)
        #expect(note.components(separatedBy: "read_tool_result:").count - 1 == 2)
        #expect(note.contains("(cut)"))
    }

    @Test("after an overflow at once, the resends leave out earlier turns' tool results")
    func compactsAfterImmediateOverflow() async throws {
        let provider = MockLLMProvider(scenes: [MockLLMProvider.Scene(.textDelta("fits now"), .messageStop(.endTurn))])
        let guarded = RunawayGuardedProvider(FailingFirst(provider, failures: 1))
        let history: [Message] = [
            .user("Export the sheet"),
            .assistant("", toolCalls: [Self.call]),
            .tool(callId: "c1", text: String(repeating: "row ", count: 2000)),
            .assistant("Exported."),
            .user("And the logs?"),
        ]
        let tool = ToolDefinition(name: "lookup", description: "Look something up.", inputSchema: .object(properties: [:]))
        let (text, error) = await Self.drain(guarded.stream(messages: history, tools: [tool], options: .init()))
        #expect(error == nil)
        #expect(text == "fits now")
        let request = provider.invocations.first?.messages ?? []
        #expect(request.count == history.count)
        #expect(request[2].textContent == RunawayGuard.omittedResult)
        #expect(request[2].toolCallId == "c1")
        #expect(provider.invocations.first?.tools.isEmpty == false)
    }

    @Test("an overflow is recognised by kind or by FoundationModels' wording")
    func overflowWording() {
        let unknown = AgentError.providerRejected(ProviderFailure(
            kind: .unknown,
            message: "Provided 4,411 tokens, but the maximum allowed is 4,096."
        ))
        #expect(RunawayGuard.isContextOverflow(unknown))
        #expect(RunawayGuard.isContextOverflow(Self.overflowError))
        #expect(!RunawayGuard.isContextOverflow(AgentError.providerFailed("offline")))
    }

    @Test("an attempt silent past the limit is cut short and sent again")
    func silenceRetries() async throws {
        let attempts = AttemptLog()
        let retries = AttemptLog()
        let runawayGuard = RunawayGuard(silenceLimit: .milliseconds(50))
        let started = ContinuousClock.now
        let stream = runawayGuard.stream(
            onRetry: { retries.add($0.reason.rawValue) },
            attempt: { _, _ in
                attempts.add("attempt")
                return attempts.count == 1 ? Self.silent() : Self.answer("back")
            }
        )
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "back")
        #expect(retries.entries == ["silentBeforeProgress"])
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test("after the retries, the last attempt offers no tools")
    func fallsBackWithoutTools() async throws {
        let provider = MockLLMProvider(scenes: [MockLLMProvider.Scene(.textDelta("plain answer"), .messageStop(.endTurn))])
        let failing = FailingFirst(provider, failures: 2)
        let guarded = RunawayGuardedProvider(failing)
        let tool = ToolDefinition(name: "lookup", description: "Look something up.", inputSchema: .object(properties: [:]))
        let (text, error) = await Self.drain(guarded.stream(messages: [.user("hi")], tools: [tool], options: .init()))
        #expect(error == nil)
        #expect(text == "plain answer")
        #expect(provider.invocations.count == 1)
        #expect(provider.invocations.first?.tools.isEmpty == true)
    }

    @Test("text on screen is never sent again, error and all")
    func committedTextStands() async throws {
        let attempts = AttemptLog()
        let stream = RunawayGuard().stream { _, _ in
            attempts.add("attempt")
            return AsyncThrowingStream { continuation in
                continuation.yield(.textDelta("partial"))
                continuation.finish(throwing: Self.overflowError)
            }
        }
        let (text, error) = await Self.drain(stream)
        #expect(text == "partial")
        #expect(error != nil)
        #expect(attempts.count == 1)
    }

    @Test("a tool call is progress: a slow tool is not cut short")
    func markedProgressHolds() async throws {
        let attempts = AttemptLog()
        let runawayGuard = RunawayGuard(silenceLimit: .milliseconds(50))
        let stream = runawayGuard.stream { _, progress in
            attempts.add("attempt")
            return AsyncThrowingStream { continuation in
                let task = Task {
                    continuation.yield(.messageStart(messageId: "m"))
                    progress.mark()
                    try? await Task.sleep(for: .milliseconds(300))
                    progress.markFinished()
                    continuation.yield(.textDelta("done"))
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
        let (text, error) = await Self.drain(stream)
        #expect(error == nil)
        #expect(text == "done")
        #expect(attempts.count == 1)
    }

    @Test("a tool call event commits the attempt; a later overflow is not retried")
    func toolCallCommits() async throws {
        let attempts = AttemptLog()
        let stream = RunawayGuard().stream { _, _ in
            attempts.add("attempt")
            return AsyncThrowingStream { continuation in
                continuation.yield(.toolCallStart(ToolCall(id: "1", name: "lookup", arguments: .object([:]))))
                continuation.finish(throwing: Self.overflowError)
            }
        }
        let (_, error) = await Self.drain(stream)
        #expect(error != nil)
        #expect(attempts.count == 1)
    }

    @Test("a request with no tools, or the guard off, passes through")
    func unguarded() async throws {
        for (runawayGuard, offersTools) in [(RunawayGuard(), false), (RunawayGuard.off, true)] {
            let attempts = AttemptLog()
            let stream = runawayGuard.stream(offersTools: offersTools) { _, _ in
                attempts.add("attempt")
                return Self.overflow()
            }
            let (_, error) = await Self.drain(stream)
            #expect(error != nil)
            #expect(attempts.count == 1)
        }
    }

    @Test("other errors are not retried")
    func otherErrorsPassThrough() async throws {
        let attempts = AttemptLog()
        let stream = RunawayGuard().stream { _, _ in
            attempts.add("attempt")
            return AsyncThrowingStream { $0.finish(throwing: AgentError.providerFailed("offline")) }
        }
        let (_, error) = await Self.drain(stream)
        #expect(error as? AgentError == .providerFailed("offline"))
        #expect(attempts.count == 1)
    }

    // MARK: Private

    private static let overflowError = AgentError.providerRejected(ProviderFailure(
        kind: .contextWindowExceeded,
        message: "Provided 4,100 tokens, but the maximum allowed is 4,096."
    ))

    private static let call = ToolCall(id: "c1", name: "lookup", arguments: .object([:]))
    private static let result = ToolExecutionResult(output: .string("3 issues found"))

    private static func toolThenSilence() -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.messageStart(messageId: "loop"))
                continuation.yield(.toolCallExecuted(call: Self.call, result: Self.result))
                try? await Task.sleep(for: .seconds(60))
                continuation.finish(throwing: Self.overflowError)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func drainEvents(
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

    private static func overflow() -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.messageStart(messageId: "runaway"))
            continuation.finish(throwing: Self.overflowError)
        }
    }

    private static func silent() -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.messageStart(messageId: "silent"))
                try? await Task.sleep(for: .seconds(60))
                continuation.finish(throwing: Self.overflowError)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func answer(_ text: String) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.messageStart(messageId: "ok"))
            continuation.yield(.textDelta(text))
            continuation.yield(.messageStop(.endTurn))
            continuation.finish()
        }
    }

    private static func drain(_ stream: AsyncThrowingStream<ProviderEvent, any Error>) async -> (String, (any Error)?) {
        var text = ""
        do {
            for try await event in stream {
                if case let .textDelta(chunk) = event {
                    text += chunk
                }
            }
        } catch {
            return (text, error)
        }
        return (text, nil)
    }
}

// MARK: - AttemptLog

private final class AttemptLog: @unchecked Sendable {
    // MARK: Internal

    var entries: [String] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.items
    }

    var count: Int {
        self.entries.count
    }

    func add(_ entry: String) {
        self.lock.lock()
        self.items.append(entry)
        self.lock.unlock()
    }

    // MARK: Private

    private let lock = NSLock()
    private var items: [String] = []
}

// MARK: - ReportLog

private final class ReportLog: @unchecked Sendable {
    // MARK: Internal

    var entries: [RunawayGuard.AttemptReport] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.items
    }

    func add(_ report: RunawayGuard.AttemptReport) {
        self.lock.lock()
        self.items.append(report)
        self.lock.unlock()
    }

    // MARK: Private

    private let lock = NSLock()
    private var items: [RunawayGuard.AttemptReport] = []
}

// MARK: - FailingFirst

/// `base`, with its first `failures` calls overflowing before output.
private final class FailingFirst: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: MockLLMProvider, failures: Int) {
        self.base = base
        self.remaining = failures
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        self.lock.lock()
        let fails = self.remaining > 0
        self.remaining -= fails ? 1 : 0
        self.lock.unlock()
        guard fails else {
            return self.base.stream(messages: messages, tools: tools, options: options)
        }
        return AsyncThrowingStream { continuation in
            continuation.finish(throwing: AgentError.providerRejected(ProviderFailure(
                kind: .contextWindowExceeded,
                message: "overflow"
            )))
        }
    }

    // MARK: Private

    private let base: MockLLMProvider
    private let lock = NSLock()
    private var remaining: Int
}
