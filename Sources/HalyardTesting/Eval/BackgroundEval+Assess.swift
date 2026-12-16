import Foundation
import Halyard

// MARK: - BackgroundEval + model

extension BackgroundEval {
    /// The scripted model of a case. It reads the conversation as a real
    /// model would, so a turn finished after a stop, or a question asked
    /// again, picks up where the thread is: it makes the first scripted
    /// call the thread does not show done, and replies once both are.
    static func model(providerRunsTools: Bool, watch: AwayWatch) -> any LLMProvider {
        let reading = ConversationReadingModel(
            calls: Self.calls,
            reply: Self.replyPieces,
            providerRunsTools: providerRunsTools
        )
        return TickingModel(
            reading,
            watch: watch,
            runsTools: providerRunsTools ? ConversationFixtures.sideEffectTools.map(\.anyTool) : []
        )
    }

    static let calls = [
        ScriptedToolCall("mail__send_email", arguments: ["to": "ana@example.com", "body": "Running late."]),
        ScriptedToolCall("calendar__create_event", arguments: ["title": "Meeting with Ana", "time": "15:00"]),
    ]

    // swiftlint:disable:next function_parameter_count
    static func outcome(
        _ arm: Arm,
        _ point: Int,
        _ providerRunsTools: Bool,
        _ away: Away,
        _ result: RunResult,
        saved: [Message],
        watch: AwayWatch
    ) -> Outcome {
        let answered = Self.answers(saved)
        let tools = ConversationFixtures.sideEffectTools.map(\.definition.name)
        return Outcome(
            arm: arm,
            point: point,
            providerRunsTools: providerRunsTools,
            away: away,
            backgroundedAt: result.backgroundedAt,
            callsWhileAway: watch.callsWhileAway,
            eventsWhileAway: watch.eventsWhileAway,
            effects: result.plans.flatMap(\.effects),
            toldUnknown: tools.filter { tool in
                saved.contains {
                    $0.role == .tool && $0.textContent.contains(ToolCallRecord.unknownOutcomeText(toolName: tool))
                }
            },
            answered: answered,
            questionsAsked: saved.filter { $0.role == .user }.count,
            streamedBeforeAway: Self.showsReply(result.shownPoints),
            cutReplyKept: saved.contains(where: \.isInterruptedReply) || result.answeredBeforeRelaunch,
            orphans: ConversationRunner.orphanedToolResults(in: saved),
            hung: result.hung
        )
    }
}

// MARK: - BackgroundEval + checks

extension BackgroundEval {
    /// Whether the agent had read reply text from its last model call
    /// by the last of `points`.
    static func showsReply(_ points: [String]) -> Bool {
        guard let call = points.lastIndex(of: "model.call") else {
            return false
        }
        return points[(call + 1)...].contains("model.text")
    }

    /// Whether the thread holds the whole reply after its last question.
    static func answers(_ saved: [Message]) -> Bool {
        let reply = Self.replyPieces.joined()
        let lastQuestion = saved.lastIndex { $0.role == .user } ?? -1
        return saved.suffix(from: lastQuestion + 1).contains {
            $0.role == .assistant && !$0.isInterruptedReply && $0.textContent.contains(reply)
        }
    }
}

// MARK: - BackgroundEval + assessment

extension BackgroundEval {
    /// H3's claim.
    public static let claim = "Sent to the background at any point of a tool turn, the app runs no model call "
        + "while away, runs no side effect twice and loses none silently, keeps a reply it had started, "
        + "and answers the question on return or relaunch without the user asking again."

    /// H3's verdict over one arm's outcomes.
    public static func assess(_ outcomes: [Outcome]) -> Assessment {
        var tally = Tally()
        for outcome in outcomes where outcome.backgroundedAt != nil {
            tally.add(outcome)
        }
        let holds = tally.points > 0 && tally.callsWhileAway == 0 && tally.eventsWhileAway == 0 && tally
            .twice == 0 && tally.silentlyLost == 0
            && tally.answeredUnasked == tally.points && tally.cutRepliesLost == 0 && tally.orphans == 0
            && tally.hung == 0
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement("points backgrounded", Double(tally.points)),
                Measurement("model calls while away", Double(tally.callsWhileAway)),
                Measurement("model output read while away", Double(tally.eventsWhileAway)),
                Measurement("side effects run twice", Double(tally.twice), unit: "of \(tally.points * 2)"),
                Measurement("side effects lost without a word", Double(tally.silentlyLost)),
                Measurement("calls reported as outcome unknown", Double(tally.reportedUnknown)),
                Measurement(
                    "answered without asking again",
                    Double(tally.answeredUnasked),
                    unit: "of \(tally.points)"
                ),
                Measurement("questions the user had to repeat", Double(tally.repeated)),
                Measurement(
                    "started replies lost",
                    Double(tally.cutRepliesLost),
                    unit: "of \(tally.streamedAtKill) killed mid-reply"
                ),
                Measurement("orphaned tool results", Double(tally.orphans)),
                Measurement("cases that hung", Double(tally.hung)),
            ],
            evidence: Array(tally.evidence.prefix(40))
        )
    }

    private static func cell(_ measurement: Measurement) -> String {
        let number = String(Int(measurement.value))
        return measurement.unit.isEmpty ? number : "\(number) \(measurement.unit)"
    }

    /// Both arms, as a report section.
    public static func report() async -> (markdown: String, verdicts: [Arm: Assessment]) {
        var verdicts: [Arm: Assessment] = [:]
        var lines = [
            "## H3: backgrounding",
            "",
            "Claim: \(Self.claim)",
            "",
        ]
        for arm in Arm.allCases {
            let outcomes = await Self.run(arm)
            let assessment = Self.assess(outcomes)
            verdicts[arm] = assessment
            lines.append("### \(arm.rawValue): **\(assessment.verdict.rawValue)**")
            lines.append("")
            lines.append("| Shape | Away | " + assessment.measurements.map(\.name).joined(separator: " | ") + " |")
            lines.append("|---|---|" + String(repeating: "---|", count: assessment.measurements.count))
            for shape in [false, true] {
                for away in Away.allCases {
                    let slice = outcomes.filter { $0.providerRunsTools == shape && $0.away == away }
                    let values = Self.assess(slice).measurements.map(Self.cell)
                    lines.append(
                        "| \(shape ? "model runs tools" : "Halyard runs tools") | \(away.rawValue) | "
                            + values.joined(separator: " | ") + " |"
                    )
                }
            }
            lines.append("")
            lines.append(contentsOf: assessment.evidence.map { "- \($0)" })
            lines.append("")
        }
        return (lines.joined(separator: "\n"), verdicts)
    }
}

// MARK: - Tally

/// H3's counts over the backgrounded outcomes.
private struct Tally {
    var points = 0
    var callsWhileAway = 0
    var eventsWhileAway = 0
    var twice = 0
    var silentlyLost = 0
    var reportedUnknown = 0
    var answeredUnasked = 0
    var repeated = 0
    var streamedAtKill = 0
    var cutRepliesLost = 0
    var orphans = 0
    var hung = 0
    var evidence: [String] = []

    mutating func add(_ outcome: BackgroundEval.Outcome) {
        self.points += 1
        let label = "\(outcome.providerRunsTools ? "model-run" : "halyard-run") point \(outcome.point) "
            + "(\(outcome.backgroundedAt ?? "-")), \(outcome.away.rawValue)"
        self.callsWhileAway += outcome.callsWhileAway
        self.eventsWhileAway += outcome.eventsWhileAway
        if outcome.eventsWhileAway > 0 {
            self.evidence.append("\(label): \(outcome.eventsWhileAway) piece(s) of model output read while away")
        }
        if outcome.callsWhileAway > 0 {
            self.evidence.append("\(label): \(outcome.callsWhileAway) model call(s) while away")
        }
        for tool in ConversationFixtures.sideEffectTools.map(\.definition.name) {
            let count = outcome.effects.filter { $0 == tool }.count
            let unknown = outcome.toldUnknown.contains(tool)
            if count > 1 {
                self.twice += 1
                self.evidence.append("\(label): \(tool) ran \(count) times")
            } else if count == 0, !unknown {
                self.silentlyLost += 1
                self.evidence.append("\(label): \(tool) never ran, model not told")
            }
            self.reportedUnknown += unknown ? 1 : 0
        }
        if outcome.answered, outcome.questionsAsked == 1 {
            self.answeredUnasked += 1
        } else if !outcome.answered {
            self.evidence.append("\(label): question left unanswered")
        }
        self.repeated += max(0, outcome.questionsAsked - 1)
        if outcome.away == .killed, outcome.streamedBeforeAway {
            self.streamedAtKill += 1
            if !outcome.cutReplyKept {
                self.cutRepliesLost += 1
                self.evidence.append("\(label): the reply it had started was lost")
            }
        }
        self.orphans += outcome.orphans
        if outcome.hung {
            self.hung += 1
            self.evidence.append("\(label): hung")
        }
    }
}

// MARK: - TickingModel

/// A model whose calls and events are points of the case's plan, and
/// which counts calls made while the app is away.
final class TickingModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    /// - Parameter runsTools: The tools the model runs itself, as
    ///   FoundationModels does: each reported call is run through a
    ///   `ToolInvocationPipeline` when the agent reads it.
    init(_ base: any LLMProvider, watch: BackgroundEval.AwayWatch, runsTools: [AnyTool] = []) {
        self.base = base
        self.watch = watch
        self.tools = Dictionary(runsTools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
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
        self.watch.noteCall()
        let plan = CrashPlan.current
        let inner = self.base.stream(messages: messages, tools: tools, options: options)
        let reader = Reader(inner.makeAsyncIterator())
        let watch = self.watch
        let tools = self.tools
        var started = false
        // Each event is a point when the agent reads it, not before: a
        // stop or a kill at a point lands on the event the agent is
        // reading, whatever the model has made ahead.
        return AsyncThrowingStream {
            if !started {
                started = true
                try plan?.tick("model.call")
            }
            guard let event = try await reader.next() else {
                return nil
            }
            switch event {
            case .textDelta,
                 .toolCallStart,
                 .toolCallDelta:
                watch.noteEvent()
            default:
                break
            }
            if case .textDelta = event {
                try plan?.tick("model.text")
            } else {
                try plan?.tick("model.event")
            }
            if case let .toolCallExecuted(call, _) = event, let tool = tools[call.name] {
                return try await .toolCallExecuted(call: call, result: Self.run(call, tool))
            }
            return event
        }
    }

    // MARK: Private

    private let base: any LLMProvider
    private let watch: BackgroundEval.AwayWatch
    private let tools: [String: AnyTool]

    /// Run a call the model made itself, as `FoundationModelsProvider`
    /// does: through a pipeline made in the run, so it journals to the
    /// run's ledger and answers to its stop.
    private static func run(_ call: ToolCall, _ tool: AnyTool) async throws -> ToolExecutionResult {
        let pipeline = ToolInvocationPipeline(timeout: .seconds(10))
        let invocation = await pipeline.invoke(call, effect: tool.definition.effect) {
            try await .json(tool.invoke(call.arguments, ToolContext(runId: UUID())))
        }
        return invocation.result
    }
}

// MARK: - ConversationReadingModel

/// A stateless scripted model: each request, the first scripted call the
/// conversation does not show done (a call with a result that does not
/// say it was not run), or the reply in pieces once all are. With
/// `providerRunsTools` it reports every call left as already run, then
/// replies, in one response.
final class ConversationReadingModel: LLMProvider, @unchecked Sendable {
    // MARK: Lifecycle

    init(calls: [ScriptedToolCall], reply: [String], providerRunsTools: Bool) {
        self.calls = calls
        self.reply = reply
        self.providerRunsTools = providerRunsTools
    }

    // MARK: Internal

    var capabilities: ProviderCapabilities {
        ProviderCapabilities(modelIdentifier: "eval.reading", supportsToolUse: true)
    }

    func stream(
        messages: [Message],
        tools _: [ToolDefinition],
        options _: GenerationOptions
    ) -> AsyncThrowingStream<ProviderEvent, any Error> {
        let request = self.lock.withLock {
            self.requests += 1
            return self.requests
        }
        let left = self.calls.filter { call in !Self.done(call, in: messages) }
        let ids = left.indices.map { "r\(request)c\($0)" }
        var events: [ProviderEvent] = [.messageStart(messageId: "r\(request)")]
        let reply: [ProviderEvent] = self.reply.map { .textDelta($0) } + [.messageStop(.endTurn)]
        if self.providerRunsTools {
            for (call, id) in zip(left, ids) {
                events.append(.toolCallExecuted(
                    call: ToolCall(id: id, name: call.name, arguments: call.arguments),
                    result: ToolExecutionResult(output: .object([:]), isError: false, duration: .zero)
                ))
            }
            events += reply
        } else if let call = left.first, let id = ids.first {
            events += [
                .toolCallStart(ToolCall(id: id, name: call.name, arguments: call.arguments)),
                .toolCallEnd(id: id),
                .messageStop(.toolUse),
            ]
        } else {
            events += reply
        }
        return AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    // MARK: Private

    private let calls: [ScriptedToolCall]
    private let reply: [String]
    private let providerRunsTools: Bool
    private let lock = NSLock()
    private var requests = 0

    private static func done(_ call: ScriptedToolCall, in messages: [Message]) -> Bool {
        let answered = Set(messages.compactMap { message -> String? in
            guard message.role == .tool, !message.textContent.contains("was not run") else {
                return nil
            }
            return message.toolCallId
        })
        return messages.flatMap(\.toolCalls).contains { made in
            made.name == call.name && made.arguments == call.arguments && answered.contains(made.id)
        }
    }
}

// MARK: - Reader

/// Holds an iterator for an unfolding stream.
private final class Reader: @unchecked Sendable {
    // MARK: Lifecycle

    init(_ iterator: AsyncThrowingStream<ProviderEvent, any Error>.AsyncIterator) {
        self.iterator = iterator
    }

    // MARK: Internal

    func next() async throws -> ProviderEvent? {
        try await self.iterator.next()
    }

    // MARK: Private

    private var iterator: AsyncThrowingStream<ProviderEvent, any Error>.AsyncIterator
}
