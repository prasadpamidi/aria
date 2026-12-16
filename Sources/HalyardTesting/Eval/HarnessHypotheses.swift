import Foundation
import Halyard

// MARK: - HarnessHypotheses

/// The roadmap's claims, written as properties the harness should have.
///
/// Ids match the roadmap doc (R = reliability, F = facts and memory,
/// T = tool surfacing, M = mobile cost). A `fails` verdict on the
/// baseline arm is a finding; the same hypothesis holding on a
/// candidate arm is evidence the proposed change works.
public enum HarnessHypotheses {
    // MARK: Public

    // MARK: History and loop

    public static let historySavedExactly = Hypothesis(
        id: "R1",
        layer: .history,
        claim: "Every message of a long chat is saved exactly once, in order.",
        scripts: [ConversationFixtures.longChat, ConversationFixtures.memoryLife, ConversationFixtures.toolHeavy]
    ) { traces in
        let broken = traces.filter { !$0.finalHistory.isIntact }
        let missing = traces.reduce(0) { $0 + $1.finalHistory.missing.count }
        let foreign = traces.reduce(0) { $0 + $1.finalHistory.foreign.count }
        let evidence = broken.map { trace in
            let first = trace.firstHistoryDivergence.map { "turn \($0 + 1)" } ?? "?"
            let sample = trace.finalHistory.missing.first ?? trace.finalHistory.foreign.first ?? ""
            return "\(trace.script.name): diverges at \(first); e.g. \(sample.prefix(70))"
        }
        return Assessment(
            broken.isEmpty ? .holds : .fails,
            [
                Measurement("scripts intact", Double(traces.count - broken.count), unit: "of \(traces.count)"),
                Measurement("messages lost", Double(missing)),
                Measurement("messages not said", Double(foreign)),
            ],
            evidence: evidence
        )
    }

    public static let injectedContextNotSaved = Hypothesis(
        id: "R1b",
        layer: .history,
        claim: "Injected context (recalled memories, summaries) is never saved as conversation.",
        scripts: [ConversationFixtures.recallChat, ConversationFixtures.memoryLife, ConversationFixtures.longChat]
    ) { traces in
        // A saved system message is the obvious leak; the injected
        // text turning up inside any saved message is the subtle one.
        let markers = [ReferenceStack.memoryPrefix, HistorySummarizationMiddleware.summaryPrefix]
        let injected = traces.flatMap { trace in
            trace.finalHistory.persisted.filter { key in
                key.hasPrefix("system:") || markers.contains { key.contains($0.prefix(24)) }
            }
        }
        let recalls = traces.reduce(0) { $0 + $1.turns.filter { !$0.probe.recalled.isEmpty }.count }
        let summaries = traces
            .reduce(0) { $0 + $1.turns.reduce(0) { $0 + ($1.probe.auxiliaryCalls["summarize"] ?? 0) } }
        guard recalls + summaries > 0 else {
            return Assessment(.inconclusive, evidence: ["nothing was recalled or summarized, so nothing was injected"])
        }
        return Assessment(
            injected.isEmpty ? .holds : .fails,
            [
                Measurement("injected messages saved", Double(injected.count)),
                Measurement("turns that recalled", Double(recalls)),
                Measurement("summaries made", Double(summaries)),
            ],
            evidence: injected.prefix(3).map { String($0.prefix(80)) }
        )
    }

    public static let interruptedTurnSaved = Hypothesis(
        id: "R1d",
        layer: .history,
        claim: "A turn that ends in an error still saves what the user said and every step that finished.",
        scripts: [ConversationFixtures.interruptedChat]
    ) { traces in
        let missing = traces.flatMap(\.finalHistory.missing)
        let foreign = traces.flatMap(\.finalHistory.foreign)
        let intact = missing.isEmpty && foreign.isEmpty
        return Assessment(
            intact ? .holds : .fails,
            [
                Measurement("messages lost", Double(missing.count)),
                Measurement("messages not said", Double(foreign.count)),
            ],
            evidence: missing.prefix(3).map { "lost \($0.prefix(70))" } + foreign.prefix(3)
                .map { "extra \($0.prefix(70))" }
        )
    }

    public static let unknownToolRecoverable = Hypothesis(
        id: "R2",
        layer: .loop,
        claim: "A call to a tool that doesn't exist is reported to the model, not fatal to the turn.",
        scripts: [ConversationFixtures.unknownTool]
    ) { traces in
        let turns = traces.flatMap(\.turns)
        let errored = turns.filter { $0.error != nil }
        // Reported, not just survived: the step after the bad call reads
        // a result that names the bad tool and lists a real one.
        let results = turns.flatMap(\.steps).compactMap(\.lastToolResult)
        let offered = Set(turns.flatMap(\.steps).flatMap(\.toolNames))
        let told = results.contains { result in
            result.contains("weather_lookup") && offered.contains { result.contains($0) }
        }
        return Assessment(
            errored.isEmpty && told ? .holds : .fails,
            [
                Measurement("turns ended by an error", Double(errored.count)),
                Measurement("model told the real tool names", told ? 1 : 0),
            ],
            evidence: errored.map { "turn \($0.index + 1): \(($0.error ?? "").prefix(80))" }
                + results.prefix(1).map { "result: \($0.prefix(100))" }
        )
    }

    public static let unknownToolLoopEnds = Hypothesis(
        id: "R2b",
        layer: .loop,
        claim: "A model that keeps calling a made-up tool still answers the turn.",
        scripts: [ConversationFixtures.unknownToolRepeated]
    ) { traces in
        let turns = traces.flatMap(\.turns)
        let unanswered = turns.filter(\.answer.isEmpty)
        let steps = turns.map(\.steps.count).max() ?? 0
        return Assessment(
            unanswered.isEmpty ? .holds : .fails,
            [
                Measurement("turns left without an answer", Double(unanswered.count), unit: "of \(turns.count)"),
                Measurement("most steps in a turn", Double(steps)),
            ],
            evidence: unanswered.map { "turn \($0.index + 1): \($0.toolsCalled.count) made-up calls, no answer" }
        )
    }

    // MARK: Memory

    public static let extractionRunsEachTurn = Hypothesis(
        id: "F1",
        layer: .memory,
        claim: "Automatic fact extraction runs once per user turn.",
        scripts: [ConversationFixtures.memoryLife, ConversationFixtures.factsInToolTurns]
    ) { traces in
        let turns = traces.reduce(0) { $0 + $1.turns.count }
        let calls = traces.flatMap(\.turns).reduce(0) { $0 + ($1.probe.auxiliaryCalls["extract"] ?? 0) }
        return Assessment(
            calls == turns ? .holds : .fails,
            [Measurement("extractor calls", Double(calls), unit: "for \(turns) turns")]
        )
    }

    public static let statedFactsProposed = Hypothesis(
        id: "F1b",
        layer: .memory,
        claim: "Facts the user states are proposed for memory on that turn.",
        scripts: [ConversationFixtures.memoryLife, ConversationFixtures.factsInToolTurns]
    ) { traces in
        Self.expectationRate(traces, prefix: "fact not proposed") { $0.factsProposed.count }
    }

    public static let proposalCarriesSource = Hypothesis(
        id: "F1c",
        layer: .memory,
        claim: "Each proposed fact carries the words of the turn that stated it, even after the window trims them.",
        scripts: [ConversationFixtures.factsInToolTurns]
    ) { traces in
        // Avyra's gate checks a proposal against `sourceText`, so a
        // fact attached to the wrong words is rejected or, worse,
        // accepted on another turn's say-so.
        let turns = traces.flatMap(\.turns)
        let proposals = turns.flatMap { turn in turn.probe.proposals.map { (turn, $0) } }
        guard !proposals.isEmpty else {
            return Assessment(.fails, evidence: ["no fact was proposed, so no provenance could be checked"])
        }
        let mismatched = proposals.filter { turn, proposal in
            proposal.metadata["sourceText"] != .string(turn.user)
        }
        return Assessment(
            mismatched.isEmpty ? .holds : .fails,
            [
                Measurement(
                    "proposals with the turn's words",
                    Double(proposals.count - mismatched.count),
                    unit: "of \(proposals.count)"
                ),
            ],
            evidence: mismatched.prefix(3).map { turn, proposal in
                let attached = proposal.metadata["sourceText"]?.stringValue ?? "nothing"
                return "turn \(turn.index + 1) '\(proposal.fact)': attached \(attached.prefix(60))"
            }
        )
    }

    public static let changedFactReplacesOld = Hypothesis(
        id: "F2",
        layer: .memory,
        claim: "When a fact changes (a move), the new value replaces the old one.",
        scripts: [ConversationFixtures.memoryLife]
    ) { traces in
        guard let memories = traces.first?.turns.last?.memories, !memories.isEmpty else {
            return Assessment(.inconclusive, evidence: ["memory is empty: nothing was stored to update"])
        }
        let hasNew = memories.contains { $0.localizedCaseInsensitiveContains("austin") }
        let hasOld = memories.contains { $0.localizedCaseInsensitiveContains("dublin") }
        return Assessment(
            hasNew && !hasOld ? .holds : .fails,
            [Measurement("stored facts", Double(memories.count))],
            evidence: ["new value stored: \(hasNew)", "old value still stored: \(hasOld)"] + memories.sorted().prefix(4)
        )
    }

    // MARK: Recall

    public static let offTopicRecallsNothing = Hypothesis(
        id: "F3",
        layer: .recall,
        claim: "Turns unrelated to the user recall no personal memories.",
        scripts: [ConversationFixtures.memoryLife]
    ) { traces in
        guard Self.memoryWasStored(traces) else {
            return Assessment(.inconclusive, evidence: ["memory is empty: recall had nothing to return"])
        }
        return Self.expectationRate(traces, prefix: "recalled but should not be") { $0.notRecalled.count }
    }

    public static let onTopicRecallsFact = Hypothesis(
        id: "F3b",
        layer: .recall,
        claim: "Turns about the user recall the relevant, current fact.",
        scripts: [ConversationFixtures.memoryLife]
    ) { traces in
        guard Self.memoryWasStored(traces) else {
            return Assessment(.inconclusive, evidence: ["memory is empty: recall had nothing to return"])
        }
        // "Current" counts: an on-topic turn that also recalls the
        // value the user replaced (Dublin after the move) puts a stale
        // fact in front of the model, so it fails even though the
        // relevant one was recalled too. Without this, an arm that
        // recalls everything holds by recalling the right fact among
        // the wrong ones.
        var total = 0
        var failures: [String] = []
        for trace in traces {
            for (turn, script) in zip(trace.turns, trace.script.turns) where !script.expect.recalled.isEmpty {
                total += script.expect.recalled.count + script.expect.notRecalled.count
                failures += turn.expectationFailures
                    .filter { $0.hasPrefix("not recalled") || $0.hasPrefix("recalled but should not be") }
                    .map { "turn \(turn.index + 1): \($0)" }
            }
        }
        guard total > 0 else {
            return Assessment(.inconclusive)
        }
        return Assessment(
            failures.isEmpty ? .holds : .fails,
            [
                Measurement("expectations met", Double(total - failures.count), unit: "of \(total)"),
                Measurement("rate", Double(total - failures.count) / Double(total) * 100, unit: "%"),
            ],
            evidence: Array(failures.prefix(4))
        )
    }

    // MARK: Tools and cost

    public static let followUpKeepsTool = Hypothesis(
        id: "T1",
        layer: .tools,
        claim: "A follow-up turn that doesn't name its tool is still offered it.",
        scripts: [ConversationFixtures.toolFollowUps]
    ) { traces in
        Self.expectationRate(traces, prefix: "tool not offered") { $0.toolsOffered.count }
    }

    public static let toolCostFlat = Hypothesis(
        id: "T2",
        layer: .cost,
        claim: "Tokens spent on tools per request stay flat as the chat grows (last 3 turns ≤ 1.25× turns 2–4).",
        scripts: [ConversationFixtures.toolHeavy]
    ) { traces in
        guard let trace = traces.first, trace.turns.count >= 6 else {
            return Assessment(.inconclusive)
        }
        // The turn's last request: it carries this turn's result too.
        let perTurn = trace.turns.map { Double($0.steps.last?.toolTokens ?? 0) }
        let early = Self.mean(perTurn[1...3])
        let late = Self.mean(perTurn.suffix(3))
        let growth = early > 0 ? late / early : 0
        let peakShare = trace.turns.flatMap(\.steps).map { step in
            step.totalTokens > 0 ? Double(step.toolTokens) / Double(step.totalTokens) : 0
        }.max() ?? 0
        return Assessment(
            growth <= 1.25 ? .holds : .fails,
            [
                Measurement("tool tokens, turns 2–4", early.rounded()),
                Measurement("tool tokens, last 3", late.rounded()),
                Measurement("growth", growth, unit: "×"),
                Measurement("peak share of request", peakShare * 100, unit: "%"),
            ],
            evidence: ["per turn: " + perTurn.map { String(Int($0)) }.joined(separator: " ")]
        )
    }

    public static let requestsFitBudget = Hypothesis(
        id: "A1",
        layer: .context,
        claim: "Every request the assembler builds fits its context budget.",
        scripts: [ConversationFixtures.toolHeavy, ConversationFixtures.longChat]
    ) { traces in
        let allocations = traces.flatMap(\.turns).flatMap(\.probe.allocations)
        guard !allocations.isEmpty else {
            return Assessment(.inconclusive, evidence: ["no context assembler in this arm"])
        }
        let over = allocations.filter { $0.totalTokens > $0.budgetAvailable }
        let truncated = allocations.reduce(0) { $0 + $1.toolResultsTruncated }
        let dropped = allocations.reduce(0) { $0 + $1.messagesDropped }
        return Assessment(
            over.isEmpty ? .holds : .fails,
            [
                Measurement("requests over budget", Double(over.count), unit: "of \(allocations.count)"),
                Measurement("tool results truncated", Double(truncated)),
                Measurement("messages dropped", Double(dropped)),
            ]
        )
    }

    public static let oneHiddenCallPerTurn = Hypothesis(
        id: "M5",
        layer: .cost,
        claim: "A turn makes at most one hidden model call before its answer (the summary) and two in all.",
        scripts: [ConversationFixtures.longChat, ConversationFixtures.memoryLife]
    ) { traces in
        // In these stacks only the summary runs before the answer;
        // extraction and its check run after it (`afterRun`).
        let turns = traces.flatMap(\.turns)
        let counts = turns.map(\.auxiliaryCallCount)
        let before = turns.map { $0.probe.auxiliaryCalls["summarize"] ?? 0 }
        let peak = counts.max() ?? 0
        let peakBefore = before.max() ?? 0
        var byKind: [String: Int] = [:]
        for turn in turns {
            byKind.merge(turn.probe.auxiliaryCalls, uniquingKeysWith: +)
        }
        return Assessment(
            peak <= 2 && peakBefore <= 1 ? .holds : .fails,
            [
                Measurement("max per turn", Double(peak)),
                Measurement("max before the answer", Double(peakBefore)),
                Measurement("mean per turn", Self.mean(counts.map(Double.init))),
            ],
            evidence: byKind.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        )
    }

    public static let summariesReused = Hypothesis(
        id: "R6",
        layer: .cost,
        claim: "History summaries are extended and reused, not recomputed on most turns.",
        scripts: [ConversationFixtures.longChat]
    ) { traces in
        let turns = traces.flatMap(\.turns)
        let summarizing = turns.filter { ($0.probe.auxiliaryCalls["summarize"] ?? 0) > 0 }
        guard let first = summarizing.first else {
            return Assessment(.inconclusive, evidence: ["no summarization in this arm"])
        }
        let later = turns.filter { $0.index >= first.index }
        let rate = Double(summarizing.count) / Double(max(1, later.count))
        // Reused, not dropped: every turn from the first summary on
        // still sends one.
        let without = later.filter { turn in
            !(turn.steps.first?.requestText.contains(HistorySummarizationMiddleware.summaryPrefix) ?? false)
        }
        return Assessment(
            rate <= 0.5 && without.isEmpty ? .holds : .fails,
            [
                Measurement("turns that re-summarized", Double(summarizing.count), unit: "of \(later.count)"),
                Measurement("rate", rate * 100, unit: "%"),
                Measurement("turns sent without a summary", Double(without.count)),
            ],
            evidence: without.prefix(3).map { "turn \($0.index + 1): no summary in the request" }
        )
    }

    public static var all: [Hypothesis] {
        [
            historySavedExactly,
            injectedContextNotSaved,
            interruptedTurnSaved,
            unknownToolRecoverable,
            unknownToolLoopEnds,
            extractionRunsEachTurn,
            statedFactsProposed,
            proposalCarriesSource,
            changedFactReplacesOld,
            changeReplacesOnlyItsFact,
            offTopicRecallsNothing,
            onTopicRecallsFact,
            followUpKeepsTool,
            toolCostFlat,
            requestsFitBudget,
            oneHiddenCallPerTurn,
            factsSurviveHiddenCap,
            summariesReused,
            summaryLosesNothing,
            toolSafeguardsEverywhere,
            missingArgumentsDoNotRun,
            killedMidCallNeverRepeats,
            gateDecidesEverySideEffect,
            deniedCallStillAnswers,
            grantOutlivesAgent,
            gateAddsNoModelCalls,
            approvalWaitsButEnds,
            auditKeepsEveryCall,
            changedToolAsksAgain,
            secretsNeverReachRequests,
            injectedCallAsks,
            guardrailsAddNoModelCalls,
            turnEndsAtLimitWithAnswer,
            deviceConditionsShapeTurn,
            overflowRecovered,
            cutOffReplyKept,
            estimatesTrackModel,
            offlineWithholdsNetworkTools,
            cloudOutageFallsBack,
            turnsRouteByConditionsAndSize,
            requestsExtendPrevious,
            repeatsAskedAgain,
        ]
    }

    // MARK: Private

    private static func mean(_ values: some Collection<Double>) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    private static func memoryWasStored(_ traces: [ConversationTrace]) -> Bool {
        traces.contains { trace in trace.turns.contains { !$0.memories.isEmpty } }
    }

    /// Share of one kind of turn expectation that held.
    private static func expectationRate(
        _ traces: [ConversationTrace],
        prefix: String,
        count: (TurnExpectation) -> Int
    ) -> Assessment {
        let turns = traces.flatMap(\.turns)
        let total = traces.flatMap(\.script.turns).reduce(0) { $0 + count($1.expect) }
        guard total > 0 else {
            return Assessment(.inconclusive)
        }
        let failures = turns.flatMap { turn in
            turn.expectationFailures.filter { $0.hasPrefix(prefix) }.map { "turn \(turn.index + 1): \($0)" }
        }
        let rate = Double(total - failures.count) / Double(total)
        return Assessment(
            failures.isEmpty ? .holds : .fails,
            [
                Measurement("expectations met", Double(total - failures.count), unit: "of \(total)"),
                Measurement("rate", rate * 100, unit: "%"),
            ],
            evidence: Array(failures.prefix(4))
        )
    }
}

// MARK: - Probes added by fixes

extension HarnessHypotheses {
    public static let summaryLosesNothing = Hypothesis(
        id: "R6b",
        layer: .history,
        claim: "Every earlier user message reaches the model, in a summary or verbatim.",
        scripts: [ConversationFixtures.longChat]
    ) { traces in
        var checked = 0
        var lost: [String] = []
        for trace in traces {
            for turn in trace.turns {
                guard let request = turn.steps.first?.requestText else {
                    continue
                }
                for earlier in trace.turns.prefix(turn.index) {
                    checked += 1
                    // The deterministic summarizer keeps 40 characters.
                    if !request.contains(earlier.user.prefix(40)) {
                        lost.append("turn \(turn.index + 1) lost \(earlier.user.prefix(40))")
                    }
                }
            }
        }
        return Assessment(
            lost.isEmpty ? .holds : .fails,
            [Measurement("earlier messages missing", Double(lost.count), unit: "of \(checked)")],
            evidence: Array(lost.prefix(3))
        )
    }
}
