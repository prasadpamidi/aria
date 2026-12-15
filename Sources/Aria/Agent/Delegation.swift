import Foundation

// MARK: - Delegation

/// The `delegate` tool (H6, OW8): the model hands a self-contained task
/// to a child agent. The child gets a window of its own, a subset of the
/// tools, and what is left of the turn's budget. It returns a short
/// digest, so its tool results never enter the parent's context.
///
/// On a phone this keeps a research task's large results out of a 4K
/// window. The child's model calls and tokens count against the parent's
/// turn (`TurnLimits`), with one call always kept for the parent's
/// answer. Delegation is one level deep: a child can't delegate. Children
/// run one at a time, even when the model asks for two at once.
///
/// Off unless the app adds `tool` to `AgentConfig.tools`.
public struct Delegation: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - provider: The child's model. It may be the parent's.
    ///   - tools: The tools a child may use. A call can narrow them by
    ///     name; it can never add one.
    ///   - systemPrompt: The child's instructions. The digest rule is
    ///     added to them.
    ///   - maxSteps: The child's step ceiling.
    ///   - digestTokens: The longest digest, in tokens (about 4
    ///     characters each). A longer final answer is cut.
    ///   - turnLimits: The child's own limits. The parent's remaining
    ///     budget tightens them.
    ///   - toolResultPolicy: How the child bounds large results in its
    ///     own window.
    public init(
        provider: any LLMProvider,
        tools: [AnyTool],
        systemPrompt: String = Delegation.defaultSystemPrompt,
        maxSteps: Int = 6,
        digestTokens: Int = 200,
        turnLimits: TurnLimits = .standard,
        toolResultPolicy: ToolResultPolicy? = nil
    ) {
        self.provider = provider
        self.tools = tools.filter { $0.name != Self.toolName }
        self.systemPrompt = systemPrompt
        self.maxSteps = max(1, maxSteps)
        self.digestTokens = max(16, digestTokens)
        self.turnLimits = turnLimits
        self.toolResultPolicy = toolResultPolicy
    }

    // MARK: Public

    /// What a delegated run produced.
    public struct Outcome: Sendable, Equatable {
        public let digest: String
        public let modelCalls: Int
        public let outputTokens: Int
        public let toolCalls: [String]
        public let finishReason: FinishReason?
    }

    public static let toolName = "delegate"

    public static let defaultSystemPrompt = """
    You are helping another assistant with one task. Use your tools as needed, then answer with what that \
    assistant needs: facts, numbers and names, no preamble.
    """

    public let provider: any LLMProvider
    public let tools: [AnyTool]
    public let systemPrompt: String
    public let maxSteps: Int
    public let digestTokens: Int
    public let turnLimits: TurnLimits
    public let toolResultPolicy: ToolResultPolicy?

    /// The `delegate` tool.
    public var tool: AnyTool {
        let names = self.tools.map(\.name)
        return AnyTool(
            definition: ToolDefinition(
                name: Self.toolName,
                description: "Hand a self-contained task to a helper with its own tools; get back a short "
                    + "summary of what it found. Use it for research that needs several large tool results.",
                inputSchema: .object(
                    properties: [
                        "task": .string(description: "The task, complete enough to do without this chat."),
                        "tools": .array(
                            items: .string(description: "A tool name.", enumValues: names.isEmpty ? nil : names),
                            description: "The tools the helper may use. Optional: all of them when left out."
                        ),
                    ],
                    required: ["task"]
                ),
                effect: .readOnly
            ),
            invoke: { arguments, _ in
                let input = try Self.input(from: arguments)
                let outcome = try await self.run(task: input.task, toolNames: input.tools)
                return .object([
                    "digest": .string(outcome.digest),
                    "tool_calls": .number(Double(outcome.toolCalls.count)),
                ])
            }
        )
    }

    /// The digest of `answer`: at most `tokens` tokens (4 characters
    /// each), cut at a word where it can be.
    public static func digest(_ answer: String, tokens: Int) -> String {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = tokens * 4
        guard text.count > limit else {
            return text
        }
        let cut = text.prefix(limit - 1)
        let atWord = cut.lastIndex(where: \.isWhitespace).map { cut[..<$0] } ?? cut
        return atWord.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Runs `task` in a child agent and returns its digest.
    public func run(task: String, toolNames: [String]? = nil) async throws -> Outcome {
        guard !Self.inChild else {
            throw AgentError.toolExecutionFailed(
                toolName: Self.toolName,
                underlying: ErrorBox(DelegationError.nested)
            )
        }
        return try await Self.queue.run {
            try await Self.$inChild.withValue(true) {
                try await self.runChild(task: task, toolNames: toolNames)
            }
        }
    }

    // MARK: Internal

    @TaskLocal static var inChild = false

    // MARK: Private

    private enum DelegationError: Error, CustomStringConvertible {
        case nested

        // MARK: Internal

        var description: String {
            "A delegated task can't delegate again. Do the task with your own tools."
        }
    }

    private struct Input: Decodable {
        let task: String
        let tools: [String]?
    }

    /// Children run one at a time across the process: a phone has one
    /// GPU, and two local generations at once only slow both.
    private static let queue = DelegationQueue()

    private static func input(from arguments: JSONValue) throws -> Input {
        let input: Input
        do {
            input = try arguments.decode(Input.self)
        } catch {
            throw AgentError.invalidToolArguments(toolName: Self.toolName, reason: String(describing: error))
        }
        guard !input.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentError.invalidToolArguments(toolName: Self.toolName, reason: "The task is empty.")
        }
        return input
    }

    private func runChild(task: String, toolNames: [String]?) async throws -> Outcome {
        let parent = TurnBudget.current
        let chosen = toolNames.map { names in self.tools.filter { names.contains($0.name) } } ?? self.tools
        let metered = MeteredProvider(self.provider)
        let words = self.digestTokens * 3 / 4
        // The parent's gate, audit and guardrails decide the child's
        // calls too. The child keeps no ledger: its calls are not the
        // parent's open calls, and a repeat after a crash re-runs the
        // whole delegated task.
        let scope = ToolCallScope.current
        let agent = Agent(config: AgentConfig(
            provider: metered,
            tools: chosen,
            systemPrompt: self.systemPrompt + "\nAnswer in at most \(words) words.",
            threadId: scope.map { "\($0.threadId)/delegate" },
            maxSteps: self.maxSteps,
            toolResultPolicy: self.toolResultPolicy,
            toolGate: scope?.gate,
            toolAudit: scope?.audit,
            guardrails: scope?.guardrails,
            turnLimits: parent?.childLimits(self.turnLimits) ?? self.turnLimits
        ))
        var answer = ""
        var calls: [String] = []
        var finish: FinishReason?
        do {
            for try await event in agent.stream(.message(.user(task))) {
                switch event {
                case .stepStart:
                    answer = ""
                case let .textDelta(delta):
                    answer += delta
                case let .toolCallRequested(call):
                    calls.append(call.name)
                case let .finish(reason):
                    finish = reason
                default:
                    break
                }
            }
        } catch {
            parent?.chargeChild(modelCalls: metered.calls, outputTokens: metered.outputTokens)
            throw error
        }
        parent?.chargeChild(modelCalls: metered.calls, outputTokens: metered.outputTokens)
        return Outcome(
            digest: Self.digest(answer, tokens: self.digestTokens),
            modelCalls: metered.calls,
            outputTokens: metered.outputTokens,
            toolCalls: calls,
            finishReason: finish
        )
    }
}

// MARK: - DelegationQueue

/// Runs one body at a time, in arrival order.
private actor DelegationQueue {
    // MARK: Internal

    func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await self.acquire()
        defer { self.release() }
        return try await body()
    }

    // MARK: Private

    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if !self.busy {
            self.busy = true
            return
        }
        await withCheckedContinuation { self.waiting.append($0) }
    }

    private func release() {
        if self.waiting.isEmpty {
            self.busy = false
        } else {
            self.waiting.removeFirst().resume()
        }
    }
}

// MARK: - MeteredProvider

/// Counts a provider's requests and the output tokens they report (or
/// about 4 characters a token when they report none).
private final class MeteredProvider: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(_ base: any LLMProvider) {
        self.base = base
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        self.base.capabilities
    }

    var calls: Int {
        self.lock.withLock { self.callCount }
    }

    var outputTokens: Int {
        self.lock.withLock { self.tokens }
    }

    func stream(
        messages: [Message],
        tools: [ToolDefinition],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        self.lock.withLock { self.callCount += 1 }
        let upstream = self.base.stream(messages: messages, tools: tools, options: options)
        return self.metered(upstream)
    }

    func stream(
        messages: [Message],
        executableTools: [AnyTool],
        options: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        self.lock.withLock { self.callCount += 1 }
        let upstream = self.base.stream(messages: messages, executableTools: executableTools, options: options)
        return self.metered(upstream)
    }

    // MARK: Private

    private let base: any LLMProvider
    private let lock = NSLock()
    private var callCount = 0
    private var tokens = 0

    private func metered(
        _ upstream: AsyncThrowingStream<ProviderEvent, any Error>
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var reported: Int?
                var characters = 0
                do {
                    for try await event in upstream {
                        switch event {
                        case let .usage(usage):
                            reported = (reported ?? 0) + usage.outputTokens
                        case let .textDelta(text):
                            characters += text.count
                        default:
                            break
                        }
                        continuation.yield(event)
                    }
                    self.add(reported ?? (characters + 3) / 4)
                    continuation.finish()
                } catch {
                    self.add(reported ?? (characters + 3) / 4)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func add(_ count: Int) {
        self.lock.withLock { self.tokens += count }
    }
}
