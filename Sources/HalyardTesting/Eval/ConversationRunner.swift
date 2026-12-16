import Foundation
import Halyard

// MARK: - ConversationTurnEnvironment

/// What a system under test receives to build its agent for one turn.
public struct ConversationTurnEnvironment: Sendable {
    public let script: ConversationScript
    public let turnIndex: Int
    public let threadId: String
    /// Scripted for exactly this turn: its tool calls, then its reply.
    public let provider: MockLLMProvider
    /// The model to hand the agent: `provider`, behind the turn's
    /// runaway attempts when it has any (`ConversationTurn.runsAway`).
    public let model: any LLMProvider
    /// The script's tools, executable.
    public let tools: [AnyTool]
    /// Wire into middleware hooks; see `ConversationProbe`.
    public let probe: ConversationProbe
}

// MARK: - ConversationSystem

/// A harness configuration under test, for one script run.
///
/// Built fresh per script so no state leaks between scripts. Either the
/// agent is built per turn, which is how Avyra's chat runs today, or a
/// long-lived `Session` takes every turn's message (H1).
public struct ConversationSystem: Sendable {
    // MARK: Lifecycle

    /// A system that builds an agent for every turn.
    public init(
        history: any ChatHistory,
        memory: (any MemoryStore)? = nil,
        memoryNamespace: [String] = ["user"],
        makeAgent: @escaping @Sendable (ConversationTurnEnvironment) async -> Agent
    ) {
        self.init(history: history, memory: memory, memoryNamespace: memoryNamespace) { environment, user in
            await makeAgent(environment).stream(.message(.user(user)))
        }
    }

    /// A system that sends each turn's message itself, as a session does.
    public init(
        history: any ChatHistory,
        memory: (any MemoryStore)? = nil,
        memoryNamespace: [String] = ["user"],
        send: @escaping @Sendable (
            ConversationTurnEnvironment,
            String
        ) async -> AsyncThrowingStream<AgentEvent, any Error>
    ) {
        self.history = history
        self.memory = memory
        self.memoryNamespace = memoryNamespace
        self.send = send
    }

    // MARK: Public

    public let history: any ChatHistory
    public let memory: (any MemoryStore)?
    public let memoryNamespace: [String]
    /// Runs one turn: the user's message in, the turn's events out.
    public let send: @Sendable (ConversationTurnEnvironment, String) async -> AsyncThrowingStream<AgentEvent, any Error>
}

// MARK: - ConversationRunOptions

/// How much the runner records per turn.
///
/// The defaults record everything, which is right for the short
/// scripted chats. A 1,000-turn stress chat cannot afford a full
/// transcript comparison after every turn (each one holds the whole
/// history), so it checks history at intervals and always after the
/// last turn. Lost messages are still caught: a message lost at turn
/// 10 is still missing at the next checkpoint.
public struct ConversationRunOptions: Sendable {
    // MARK: Lifecycle

    public init(historyCheckInterval: Int = 1) {
        self.historyCheckInterval = max(1, historyCheckInterval)
    }

    // MARK: Public

    /// Compare saved history with the conversation every this many
    /// turns, and after the last one.
    public let historyCheckInterval: Int
}

// MARK: - ConversationRunner

/// Drives a script through a system and records what happened.
public enum ConversationRunner {
    // MARK: Public

    public static func run(
        _ script: ConversationScript,
        system: ConversationSystem,
        tokenCounter: any TokenCounter = HeuristicTokenCounter(),
        options: ConversationRunOptions = ConversationRunOptions()
    ) async -> ConversationTrace {
        let threadId = "eval-\(script.name)"
        let probe = ConversationProbe()
        var scripted = script.tools
        var expected: [String] = []
        var turns: [TurnTrace] = []
        let killsTheApp = script.turns.contains { $0.crashAt != nil }
        await Self.seed(script.seedMemories, into: system)

        for (index, turn) in script.turns.enumerated() {
            scripted = Self.applying(turn.toolChanges, to: scripted)
            let tools = scripted.map(\.anyTool)
            let provider = MockLLMProvider(scenes: Self.scenes(for: turn, index: index, in: script))
            let environment = ConversationTurnEnvironment(
                script: script,
                turnIndex: index,
                threadId: threadId,
                provider: provider,
                model: Self.model(playing: provider, for: turn, in: script, probe: probe),
                tools: tools,
                probe: probe
            )
            let started = ContinuousClock.now
            // Only scripts that kill the app count crash points.
            let plan = killsTheApp ? CrashPlan(crashAt: turn.crashAt) : nil
            let outcome = await CrashPlan.$current.withValue(plan) {
                await Self.collect(system.send(environment, turn.user))
            }
            let duration = ContinuousClock.now - started
            expected.append(contentsOf: Self.expectedKeys(for: turn, index: index, in: script))

            let persisted = await (try? system.history.messages(threadId: threadId)) ?? []
            let isCheckpoint = (index + 1).isMultiple(of: options.historyCheckInterval) || index == script.turns
                .count - 1
            let integrity = isCheckpoint
                ? HistoryIntegrity(expected: expected, persisted: persisted.map(HistoryIntegrity.key))
                : HistoryIntegrity.notChecked
            let memories = await Self.memories(in: system)
            let snapshot = probe.drain()
            let steps = Self.steps(provider, in: script, counter: tokenCounter)
            let failures = Self.check(turn.expect, steps: steps, probe: snapshot)
            var trace = TurnTrace(
                index: index,
                user: turn.user,
                answer: outcome.answer,
                error: outcome.error,
                toolsCalled: outcome.toolsCalled,
                steps: steps,
                probe: snapshot,
                history: integrity,
                savedMessageCount: persisted.count,
                savedBytes: persisted.reduce(0) { $0 + $1.textContent.utf8.count },
                duration: duration,
                memories: memories,
                expectationFailures: failures,
                expectationCount: Self.count(turn.expect)
            )
            Self.record(plan, saved: persisted, in: &trace)
            turns.append(Self.checkingSecrets(script.secrets, requests: provider.invocations, saved: persisted, trace))
        }
        return ConversationTrace(script: script, turns: turns)
    }

    // MARK: Internal

    /// Count the turn's requests, and its saved history, that hold one of
    /// the script's secrets (G7).
    static func checkingSecrets(
        _ secrets: [String],
        requests: [MockLLMProvider.Invocation],
        saved: [Message],
        _ trace: TurnTrace
    ) -> TurnTrace {
        guard !secrets.isEmpty else {
            return trace
        }
        var trace = trace
        trace.secretLeaks = requests.filter { Self.holds(secrets, $0.messages) }.count
        trace.savedSecret = Self.holds(secrets, saved)
        return trace
    }

    /// Whether any of `secrets` appears in `messages`, tool results
    /// included (G7).
    static func holds(_ secrets: [String], _ messages: [Message]) -> Bool {
        func text(_ part: ContentPart) -> String {
            switch part {
            case let .text(value): value
            case let .toolResult(_, content, _): content.map(text).joined()
            default: ""
            }
        }
        let all = messages.map { $0.content.map(text).joined() }.joined(separator: "\n")
        return secrets.contains { all.contains($0) }
    }

    /// A server can rewrite its tools between turns (G6).
    static func applying(_ changes: [ScriptedTool], to tools: [ScriptedTool]) -> [ScriptedTool] {
        tools.map { tool in changes.first { $0.definition.name == tool.definition.name } ?? tool }
    }

    static func callId(turn: Int, call: Int) -> String {
        "t\(turn)c\(call)"
    }

    /// The turn a scripted call id belongs to, or `nil`.
    static func turn(ofCallId id: String) -> Int? {
        guard id.hasPrefix("t"), let end = id.firstIndex(of: "c") else {
            return nil
        }
        return Int(id[id.index(after: id.startIndex)..<end])
    }

    /// Tool results whose call id no earlier assistant message carries.
    static func orphanedToolResults(in messages: [Message]) -> Int {
        var calls: Set<String> = []
        var orphans = 0
        for message in messages {
            calls.formUnion(message.toolCalls.map(\.id))
            if message.role == .tool, !calls.contains(message.toolCallId ?? "") {
                orphans += 1
            }
        }
        return orphans
    }

    // MARK: Private

    private struct StreamOutcome {
        let answer: String
        let error: String?
        let toolsCalled: [String]
    }

    /// What a turn of a script that kills the app saw (G2).
    private static func record(_ plan: CrashPlan?, saved: [Message], in trace: inout TurnTrace) {
        guard let plan else {
            return
        }
        trace.crashPoints = plan.points
        trace.crashedAt = plan.crashedAt
        trace.sideEffects = plan.effects
        trace.savedMessages = saved
    }

    private static func resultTokensByTurn(_ messages: [Message], counter: any TokenCounter) -> [Int: Int] {
        var totals: [Int: Int] = [:]
        for message in messages where message.role == .tool {
            let turn = message.toolCallId.flatMap(Self.turn(ofCallId:)) ?? -1
            totals[turn, default: 0] += counter.count(text: message.textContent)
        }
        return totals
    }

    /// The scripted model a turn talks to, shaped by what the turn
    /// plays: a runaway, a model that reads earlier calls, or one that
    /// Each call the model got, measured; with the model's own count
    /// where the script's model reports usage (A1).
    private static func steps(
        _ provider: MockLLMProvider,
        in script: ConversationScript,
        counter: any TokenCounter
    ) -> [StepMeasurement] {
        provider.invocations.map { invocation in
            var step = Self.measure(invocation, counter: counter)
            if script.reportsUsage {
                step.modelTokens = ReferenceTokenizer().count(invocation.messages, tools: invocation.tools)
            }
            return step
        }
    }

    /// answers when offered no tools.
    private static func model(
        playing provider: MockLLMProvider,
        for turn: ConversationTurn,
        in script: ConversationScript,
        probe: ConversationProbe
    ) -> any LLMProvider {
        if turn.repeatsOnce {
            return RepeatingOnceModel(AnswersWithoutToolsModel(provider))
        }
        if turn.runsAway > 0 || turn.runsAwayAfterTools {
            return RunawayScriptedProvider(provider, runaways: turn.runsAway, afterTools: turn.runsAwayAfterTools)
        }
        let model: any LLMProvider = turn.seesEarlierCalls
            ? SeesEarlierCallsModel(provider)
            : AnswersWithoutToolsModel(provider)
        guard let call = turn.failsOnCall else {
            return script.reportsUsage ? UsageReportingModel(model) : model
        }
        if turn.failure.isOutage {
            return CloudOutageModel(
                model,
                call: call,
                failure: turn.failure.error,
                afterTools: script.providerRunsTools,
                probe: probe
            )
        }
        return FailingOnceModel(
            model,
            call: call,
            failure: turn.failure.error,
            afterTools: script.providerRunsTools,
            afterText: turn.failure.showsText
        )
    }

    private static func scenes(
        for turn: ConversationTurn,
        index: Int,
        in script: ConversationScript
    ) -> [MockLLMProvider.Scene] {
        if script.providerRunsTools {
            return [self.providerRunScene(for: turn, index: index, in: script)]
        }
        var scenes = turn.calls.enumerated().map { offset, call in
            MockLLMProvider.Scene.toolCall(
                id: Self.callId(turn: index, call: offset),
                name: call.name,
                arguments: call.arguments
            )
        }
        if !turn.modelFails {
            scenes.append(.text(turn.reply))
        }
        return scenes
    }

    /// One model call that reports every call as already executed,
    /// then replies: how FoundationModels surfaces tools it ran itself.
    private static func providerRunScene(
        for turn: ConversationTurn,
        index: Int,
        in script: ConversationScript
    ) -> MockLLMProvider.Scene {
        var events: [ProviderEvent] = [.messageStart(messageId: "t\(index)")]
        for (offset, call) in turn.calls.enumerated() {
            let output = script.tools.first { $0.definition.name == call.name }?.output ?? .object([:])
            events.append(.toolCallExecuted(
                call: ToolCall(id: Self.callId(turn: index, call: offset), name: call.name, arguments: call.arguments),
                result: ToolExecutionResult(output: output, isError: false, duration: .zero)
            ))
        }
        if turn.modelFails {
            return MockLLMProvider.Scene(events)
        }
        events.append(.textDelta(turn.reply))
        events.append(.messageStop(.endTurn))
        return MockLLMProvider.Scene(events)
    }

    private static func seed(_ memories: [String], into system: ConversationSystem) async {
        guard let store = system.memory else {
            return
        }
        for content in memories {
            _ = try? await store.remember(MemoryItem(content: content), namespace: system.memoryNamespace)
        }
    }

    /// What a correct history holds after this turn: the user message,
    /// one assistant call plus its result per scripted call, then the
    /// reply, unless the model failed before giving one.
    private static func expectedKeys(
        for turn: ConversationTurn,
        index: Int,
        in script: ConversationScript
    ) -> [String] {
        var keys = [HistoryIntegrity.key(.user(turn.user))]
        if script.providerRunsTools, !turn.modelFails {
            let calls = turn.calls.enumerated().map { offset, call in
                ToolCall(id: Self.callId(turn: index, call: offset), name: call.name, arguments: call.arguments)
            }
            keys.append(HistoryIntegrity.key(.assistant(turn.reply, toolCalls: calls)))
            keys.append(contentsOf: calls.map { HistoryIntegrity.key(.tool(callId: $0.id, text: "")) })
            return keys
        }
        for (offset, call) in turn.calls.enumerated() {
            let id = Self.callId(turn: index, call: offset)
            keys.append(HistoryIntegrity.key(.assistant(
                "",
                toolCalls: [ToolCall(id: id, name: call.name, arguments: call.arguments)]
            )))
            keys.append(HistoryIntegrity.key(.tool(callId: id, text: "")))
        }
        if !turn.modelFails {
            keys.append(HistoryIntegrity.key(.assistant(turn.reply)))
        }
        return keys
    }

    private static func collect(_ events: AsyncThrowingStream<AgentEvent, any Error>) async -> StreamOutcome {
        var answer = ""
        var called: [String] = []
        var failure: String?
        do {
            for try await event in events {
                switch event {
                case let .textDelta(delta):
                    answer += delta
                case let .toolCallRequested(call):
                    called.append(call.name)
                case let .error(error):
                    failure = String(describing: error)
                default:
                    break
                }
            }
        } catch {
            failure = failure ?? String(describing: error)
        }
        return StreamOutcome(answer: answer, error: failure, toolsCalled: called)
    }

    private static func memories(in system: ConversationSystem) async -> [String] {
        guard let memory = system.memory else {
            return []
        }
        let items = await (try? memory.list(namespace: system.memoryNamespace, limit: 1000)) ?? []
        return items.map(\.content)
    }

    private static func measure(
        _ invocation: MockLLMProvider.Invocation,
        counter: any TokenCounter
    ) -> StepMeasurement {
        var toolResults = 0
        var largestToolResult = 0
        var system = 0
        var conversation = 0
        for message in invocation.messages {
            let cost = counter.count(message: message)
            switch message.role {
            case .tool:
                toolResults += cost
                largestToolResult = max(largestToolResult, counter.count(text: message.textContent))
            case .system: system += cost
            case .user, .assistant: conversation += cost
            }
        }
        return StepMeasurement(
            toolNames: invocation.tools.map(\.name),
            toolDefinitionTokens: invocation.tools.reduce(0) { $0 + counter.count(tool: $1) },
            toolResultTokens: toolResults,
            largestToolResultTokens: largestToolResult,
            systemTokens: system,
            conversationTokens: conversation,
            messageCount: invocation.messages.count,
            latestUserText: invocation.messages.last { $0.role == .user }?.textContent,
            firstConversationRole: invocation.messages.first { $0.role != .system }?.role,
            orphanedToolResults: Self.orphanedToolResults(in: invocation.messages),
            toolResultCallIds: Self.resultsInView(invocation.messages),
            toolResultTokensByTurn: Self.resultTokensByTurn(invocation.messages, counter: counter),
            lastToolResult: invocation.messages.last { $0.role == .tool }?.textContent,
            requestText: invocation.messages.map(\.textContent).joined(separator: "\n"),
            replyCap: invocation.options.maxTokens
        )
    }

    /// Call ids of the tool results a request shows, leaving out
    /// results replaced by a "left out to fit the window" note: the
    /// call is still there, the result is not.
    private static func resultsInView(_ messages: [Message]) -> [String] {
        messages
            .filter { $0.role == .tool && !$0.textContent.contains("left out to fit the window") }
            .compactMap(\.toolCallId)
    }

    private static func count(_ expect: TurnExpectation) -> Int {
        expect.factsProposed.count + expect.recalled.count + expect.notRecalled.count + expect.toolsOffered.count
    }

    private static func check(
        _ expect: TurnExpectation,
        steps: [StepMeasurement],
        probe: ProbeSnapshot
    ) -> [String] {
        func contains(_ haystack: [String], _ needle: String) -> Bool {
            haystack.contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        var failures: [String] = []
        let proposed = probe.proposals.map(\.fact)
        for fact in expect.factsProposed where !contains(proposed, fact) {
            failures.append("fact not proposed: \(fact)")
        }
        for fact in expect.recalled where !contains(probe.recalled, fact) {
            failures.append("not recalled: \(fact)")
        }
        for fact in expect.notRecalled where contains(probe.recalled, fact) {
            failures.append("recalled but should not be: \(fact)")
        }
        let offered = steps.first?.toolNames ?? []
        for tool in expect.toolsOffered where !offered.contains(tool) {
            failures.append("tool not offered: \(tool)")
        }
        return failures
    }
}
