import Aria
import Foundation

// MARK: - StressHypotheses

/// Claims about the harness at scale: long chats, large tool surfaces,
/// large tool results.
///
/// Same shape as `HarnessHypotheses`: each is a property the harness
/// should have, measured over generated conversations, with a verdict.
/// Ids use S for scale; the tool ones continue the roadmap's T series.
/// Every request is judged against `window`, the 4,096-token budget
/// Avyra gives the on-device model, whether or not the arm itself
/// enforces a budget, so a control arm shows what an unbounded harness
/// would send a phone.
public enum StressHypotheses {
    // MARK: Public

    /// The on-device window every stress request is judged against.
    public static let window = ContextBudget(total: 4096, reservedForOutput: 768)

    /// The whole stress catalog at one scale.
    public static func all(_ scale: StressScale) -> [Hypothesis] {
        let chats = StressFixtures.longChats(scale)
        let tools = StressFixtures.manyToolsChats(scale)
        let verbose = StressFixtures.verboseToolsChats(scale)
        let results = StressFixtures.largeResultChats(scale)
        let deviceShape = StressFixtures.providerToolChats(scale)
        let longTurn = StressFixtures.longTurn(lookups: 8)
        return [
            Self.historyAtScale(chats + deviceShape),
            Self.tokensFlat(chats),
            Self.fitsWindow(chats + tools + verbose + results),
            Self.toolResultsKeepTheirCall(chats + tools + results + deviceShape + [longTurn]),
            Self.requestsStartAtUserTurn(chats + tools + results + deviceShape + [longTurn]),
            Self.turnKeepsItsResults([longTurn]),
            Self.latestValueRecalled(chats),
            Self.earlyFactsRecalled(chats),
            Self.rightToolOffered(tools),
            Self.toolCostIndependentOfSurface(tools),
            Self.toolListStable(tools),
            Self.toolsFitTheirShare(verbose),
            Self.resultBounded(results),
            Self.resultsDontPileUp(results),
            Self.resultSurvivesFollowUp(results),
            Self.questionSurvivesResult(results),
            Self.historyHoldsDigests(results),
        ]
    }

    // MARK: Long chats

    public static func historyAtScale(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S1",
            layer: .history,
            claim: "Every message of a 200–1,000-turn chat is saved exactly once, in order.",
            scripts: scripts
        ) { traces in
            let broken = traces.filter { !$0.finalHistory.isIntact }
            let missing = traces.reduce(0) { $0 + $1.finalHistory.missing.count }
            let foreign = traces.reduce(0) { $0 + $1.finalHistory.foreign.count }
            let saved = traces.reduce(0) { $0 + ($1.turns.last?.savedMessageCount ?? 0) }
            return Assessment(
                broken.isEmpty ? .holds : .fails,
                [
                    Measurement("scripts intact", Double(traces.count - broken.count), unit: "of \(traces.count)"),
                    Measurement("messages saved", Double(saved)),
                    Measurement("messages lost", Double(missing)),
                    Measurement("messages not said", Double(foreign)),
                ],
                evidence: broken.map { trace in
                    let first = trace.firstHistoryDivergence.map { "checkpoint after turn \($0 + 1)" } ?? "?"
                    let sample = trace.finalHistory.missing.first ?? trace.finalHistory.foreign.first ?? ""
                    return "\(trace.script.name): diverges by \(first); e.g. \(sample.prefix(60))"
                }
            )
        }
    }

    public static func tokensFlat(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S2",
            layer: .cost,
            claim: "Tokens per request stay flat as a chat grows: the last tenth of turns costs ≤ 1.25× the second tenth.",
            scripts: scripts
        ) { traces in
            let curves = traces.map { ($0.script.name, Self.tenths($0.turns.map(Self.requestTokens))) }
            let growths = curves.map { _, tenths in tenths[1] > 0 ? tenths[9] / tenths[1] : 0 }
            let worst = growths.max() ?? 0
            let peak = traces.flatMap(\.turns).flatMap(\.steps).map(\.totalTokens).max() ?? 0
            return Assessment(
                worst <= 1.25 ? .holds : .fails,
                [
                    Measurement("worst growth", worst, unit: "×"),
                    Measurement("peak request", Double(peak), unit: "tokens"),
                ],
                evidence: zip(curves, growths).map { curve, growth in
                    "\(curve.0) per tenth: " + curve.1.map { String(Int($0.rounded())) }.joined(separator: " ")
                        + String(format: " (%.2f×)", growth)
                }
            )
        }
    }

    public static func latestValueRecalled(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S4",
            layer: .recall,
            claim: "Hundreds of turns after a fact changes, asking about it recalls the latest value and not the old ones.",
            scripts: scripts
        ) { traces in
            Self.probeAssessment(traces, probes: [StressFixtures.Probe.location], staleMatters: true)
        }
    }

    public static func earlyFactsRecalled(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S5",
            layer: .recall,
            claim: "Facts stated in the first turns are still recalled hundreds of turns later.",
            scripts: scripts
        ) { traces in
            Self.probeAssessment(
                traces,
                probes: [StressFixtures.Probe.allergy, StressFixtures.Probe.name],
                staleMatters: false
            )
        }
    }

    // MARK: Any scenario

    /// The trigger of FoundationModels' "Unable to tokenize prompt"
    /// on the Mac: at every first failure the request went system →
    /// tool → user, a result whose call the window or the summary had
    /// cut. History alone passed all 30 turns.
    public static func toolResultsKeepTheirCall(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S12",
            layer: .context,
            claim: "Every tool result in a request arrives with the call that produced it.",
            scripts: scripts
        ) { traces in
            let steps = traces.flatMap(\.turns).flatMap(\.steps)
            let orphaned = steps.filter { $0.orphanedToolResults > 0 }
            let evidence = traces.compactMap { trace -> String? in
                for turn in trace.turns {
                    if let step = turn.steps.first(where: { $0.orphanedToolResults > 0 }) {
                        let role = step.firstConversationRole.map { "\($0)" } ?? "none"
                        return "\(trace.script.name): first at turn \(turn.index + 1), request opens with \(role)"
                    }
                }
                return nil
            }
            let count = Measurement(
                "requests with a result but not its call",
                Double(orphaned.count),
                unit: "of \(steps.count)"
            )
            return Assessment(
                orphaned.isEmpty ? .holds : .fails,
                [count],
                evidence: Array(evidence.prefix(4))
            )
        }
    }

    /// Weaker than S12: the device has not shown a request that opens
    /// with a reply to fail on its own, but chat templates expect a
    /// user message first and the cut that causes it is the same one.
    public static func requestsStartAtUserTurn(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S12b",
            layer: .context,
            claim: "Every request's conversation starts at a user message.",
            scripts: scripts
        ) { traces in
            let steps = traces.flatMap(\.turns).flatMap(\.steps)
            let midTurn = steps.filter { $0.firstConversationRole != nil && $0.firstConversationRole != .user }
            let evidence = traces.compactMap { trace -> String? in
                for turn in trace.turns {
                    if let step = turn.steps.first(where: {
                        $0.firstConversationRole != nil && $0.firstConversationRole != .user
                    }) {
                        let role = step.firstConversationRole.map { "\($0)" } ?? "none"
                        return "\(trace.script.name): first at turn \(turn.index + 1), starts with \(role)"
                    }
                }
                return nil
            }
            return Assessment(
                midTurn.isEmpty ? .holds : .fails,
                [Measurement("requests starting mid-turn", Double(midTurn.count), unit: "of \(steps.count)")],
                evidence: Array(evidence.prefix(4))
            )
        }
    }

    /// Revealed by the S12 fix: trimming now keeps whole turns and
    /// never the newest turn's question, but a turn with more calls
    /// than the window holds can only lose call-and-result pieces from
    /// its own middle. The model then answers without results it
    /// fetched moments ago, and may fetch them again.
    public static func turnKeepsItsResults(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S12c",
            layer: .context,
            claim: "The step that answers a turn still sees every result that turn fetched.",
            scripts: scripts
        ) { traces in
            var fetched = 0
            var seen = 0
            var evidence: [String] = []
            for trace in traces {
                for turn in trace.turns {
                    let calls = trace.script.turns[turn.index].calls
                    guard !calls.isEmpty, let last = turn.steps.last else {
                        continue
                    }
                    let ids = Set(calls.indices.map { ConversationRunner.callId(turn: turn.index, call: $0) })
                    let visible = ids.intersection(last.toolResultCallIds).count
                    fetched += ids.count
                    seen += visible
                    if visible < ids.count {
                        evidence.append(
                            "\(trace.script.name) turn \(turn.index + 1): \(visible) of \(ids.count) results in view"
                        )
                    }
                }
            }
            return Assessment(
                seen == fetched ? .holds : .fails,
                [Measurement("results in view when answering", Double(seen), unit: "of \(fetched)")],
                evidence: Array(evidence.prefix(4))
            )
        }
    }

    public static func fitsWindow(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S3",
            layer: .context,
            claim: "Every request fits a 4,096-token on-device window, at any chat length, tool count or result size.",
            scripts: scripts
        ) { traces in
            let limit = Self.window.available
            let steps = traces.flatMap(\.turns).flatMap(\.steps)
            let over = steps.filter { $0.totalTokens > limit }
            let evidence = traces.compactMap { trace -> String? in
                let requests = trace.turns.flatMap(\.steps)
                let overflowing = requests.filter { $0.totalTokens > limit }.count
                guard overflowing > 0 else {
                    return nil
                }
                let peak = requests.map(\.totalTokens).max() ?? 0
                return "\(trace.script.name): \(overflowing) of \(requests.count) over, peak \(peak)"
            }
            return Assessment(
                over.isEmpty ? .holds : .fails,
                [
                    Measurement("requests over the window", Double(over.count), unit: "of \(steps.count)"),
                    Measurement("window", Double(limit), unit: "tokens"),
                    Measurement("peak request", Double(steps.map(\.totalTokens).max() ?? 0), unit: "tokens"),
                ],
                evidence: evidence
            )
        }
    }

    // MARK: Internal

    /// The turn's last request: it carries everything the turn added.
    static func requestTokens(_ turn: TurnTrace) -> Double {
        Double(turn.steps.last?.totalTokens ?? 0)
    }

    /// Means of ten equal slices, oldest first.
    static func tenths(_ values: [Double]) -> [Double] {
        guard values.count >= 10 else {
            return Array(repeating: self.mean(values), count: 10)
        }
        return (0..<10).map { slice in
            let start = slice * values.count / 10
            let end = (slice + 1) * values.count / 10
            return Self.mean(values[start..<end])
        }
    }

    static func mean(_ values: some Collection<Double>) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    static func jaccard(_ lhs: [String], _ rhs: [String]) -> Double {
        let left = Set(lhs)
        let right = Set(rhs)
        let union = left.union(right)
        return union.isEmpty ? 1 : Double(left.intersection(right).count) / Double(union.count)
    }

    // MARK: Private

    /// Recall on the probe turns of the long chats.
    private static func probeAssessment(
        _ traces: [ConversationTrace],
        probes: Set<String>,
        staleMatters: Bool
    ) -> Assessment {
        let stored = traces.contains { trace in trace.turns.contains { !$0.memories.isEmpty } }
        guard stored else {
            return Assessment(.inconclusive, evidence: ["memory is empty: nothing was stored to recall"])
        }
        var asked = 0
        var missed: [String] = []
        var stale: [String] = []
        for trace in traces {
            for turn in trace.turns where probes.contains(turn.user) {
                asked += 1
                let label = "\(trace.script.name) turn \(turn.index + 1)"
                if let miss = turn.expectationFailures.first(where: { $0.hasPrefix("not recalled") }) {
                    missed.append("\(label): \(miss)")
                }
                if staleMatters,
                   let old = turn.expectationFailures.first(where: { $0.hasPrefix("recalled but should not be") }) {
                    stale.append("\(label): \(old)")
                }
            }
        }
        guard asked > 0 else {
            return Assessment(.inconclusive)
        }
        var measurements = [Measurement("recalled", Double(asked - missed.count), unit: "of \(asked) probes")]
        if staleMatters {
            measurements.append(Measurement("old value also recalled", Double(stale.count), unit: "of \(asked)"))
        }
        return Assessment(
            missed.isEmpty && stale.isEmpty ? .holds : .fails,
            measurements,
            evidence: Array((missed.prefix(2) + stale.prefix(2)).map(\.self))
        )
    }
}

// MARK: - Tools and large results

extension StressHypotheses {
    // MARK: Public

    // MARK: Many tools

    public static func rightToolOffered(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "T3",
            layer: .tools,
            claim: "With 50–200 tools whose names overlap, the tool a turn needs is offered.",
            scripts: scripts
        ) { traces in
            let total = traces.flatMap(\.script.turns).reduce(0) { $0 + $1.expect.toolsOffered.count }
            let episodes = StressFixtures.manyToolsEpisodes
            var openerMisses = 0
            var openers = 0
            var misses: [String] = []
            for trace in traces {
                for turn in trace.turns {
                    // The first turn of an episode names the service;
                    // the rest are follow-ups that don't (T1's case).
                    let opens = turn.index == 0
                        || (turn.index < episodes.count && episodes[turn.index] != episodes[turn.index - 1])
                    openers += opens ? 1 : 0
                    for failure in turn.expectationFailures where failure.hasPrefix("tool not offered") {
                        openerMisses += opens ? 1 : 0
                        let kind = opens ? "opener" : "follow-up"
                        misses
                            .append(
                                "\(trace.script.tools.count) tools, turn \(turn.index + 1) (\(kind)): \(failure.dropFirst(17))"
                            )
                    }
                }
            }
            guard total > 0 else {
                return Assessment(.inconclusive)
            }
            return Assessment(
                misses.isEmpty ? .holds : .fails,
                [
                    Measurement("offered", Double(total - misses.count), unit: "of \(total)"),
                    Measurement("openers offered", Double(openers - openerMisses), unit: "of \(openers)"),
                    Measurement(
                        "follow-ups offered",
                        Double(total - openers - misses.count + openerMisses),
                        unit: "of \(total - openers)"
                    ),
                ],
                evidence: Array(misses.prefix(4))
            )
        }
    }

    public static func toolCostIndependentOfSurface(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "T4",
            layer: .cost,
            claim: "Tool definitions cost the same per request with 200 tools as with 50 (≤ 1.1×).",
            scripts: scripts
        ) { traces in
            let sized = traces.map { trace in
                SurfaceFigure(
                    tools: trace.script.tools.count,
                    first: Self.mean(trace.turns.compactMap { $0.steps.first.map { Double($0.toolDefinitionTokens) } }),
                    second: Self.mean(trace.turns.map { Double($0.toolsOffered.count) })
                )
            }
            .sorted { $0.tools < $1.tools }
            guard let smallest = sized.first, let largest = sized.last, smallest.first > 0,
                  smallest.tools < largest.tools else {
                return Assessment(.inconclusive, evidence: ["needs two surface sizes"])
            }
            let ratio = largest.first / smallest.first
            let share = largest.first / Double(Self.window.available)
            return Assessment(
                ratio <= 1.1 ? .holds : .fails,
                [
                    Measurement("ratio", ratio, unit: "×"),
                    Measurement("tokens at \(largest.tools) tools", largest.first.rounded()),
                    Measurement("share of window", share * 100, unit: "%"),
                ],
                evidence: sized.map { size in
                    String(
                        format: "%d tools: %.0f tokens of definitions per request, %.1f tools offered",
                        size.tools,
                        size.first,
                        size.second
                    )
                }
            )
        }
    }

    /// S15: tool definitions never take more than the budget's tool
    /// share, whatever the server writes, and the tool a turn needs is
    /// still among them.
    ///
    /// On device the first turn of a many-tools chat was refused with
    /// the window full. Selection capped Avyra at six tools but never
    /// priced them, and six tools in Avyra's bridge shape cost more
    /// than the whole share.
    public static func toolsFitTheirShare(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S15",
            layer: .context,
            claim: "Tool definitions stay within their share of the window (40%), however verbose the server, "
                + "and a turn that names its tool is still offered it.",
            scripts: scripts
        ) { traces in
            let episodes = StressFixtures.manyToolsEpisodes
            let limit = Self.window.toolTokenLimit
            var steps = 0
            var over: [String] = []
            var peak = 0
            var needed = 0
            var missing: [String] = []
            for trace in traces {
                for turn in trace.turns {
                    for step in turn.steps {
                        steps += 1
                        peak = max(peak, step.toolDefinitionTokens)
                        if step.toolDefinitionTokens > limit {
                            over.append(
                                "\(trace.script.name) turn \(turn.index + 1): \(step.toolDefinitionTokens) tokens "
                                    + "for \(step.toolNames.count) tools"
                            )
                        }
                    }
                    // Openers only: a follow-up that doesn't name its
                    // service is T1's case, measured by T3.
                    let opens = turn.index == 0
                        || (turn.index < episodes.count && episodes[turn.index] != episodes[turn.index - 1])
                    guard opens else {
                        continue
                    }
                    needed += trace.script.turns[turn.index].expect.toolsOffered.count
                    for failure in turn.expectationFailures where failure.hasPrefix("tool not offered") {
                        missing.append("\(trace.script.name) turn \(turn.index + 1): \(failure)")
                    }
                }
            }
            guard steps > 0 else {
                return Assessment(.inconclusive)
            }
            return Assessment(
                over.isEmpty && missing.isEmpty ? .holds : .fails,
                [
                    Measurement("requests over the tool share", Double(over.count), unit: "of \(steps)"),
                    Measurement("tool share", Double(limit), unit: "tokens"),
                    Measurement("peak tool tokens", Double(peak)),
                    Measurement("named tool offered", Double(needed - missing.count), unit: "of \(needed)"),
                ],
                evidence: Array((over.prefix(3) + missing.prefix(3)).map(\.self))
            )
        }
    }

    public static func toolListStable(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "T5",
            layer: .tools,
            claim: "Within one task, the offered tool list stays stable from turn to turn (mean overlap ≥ 0.5).",
            scripts: scripts
        ) { traces in
            let episodes = StressFixtures.manyToolsEpisodes
            let rows = traces.map { trace -> SurfaceFigure in
                var overlaps: [Double] = []
                for index in trace.turns.indices.dropFirst()
                    where index < episodes.count && episodes[index] == episodes[index - 1] {
                    overlaps.append(Self.jaccard(trace.turns[index - 1].toolsOffered, trace.turns[index].toolsOffered))
                }
                return SurfaceFigure(
                    tools: trace.script.tools.count,
                    first: Self.mean(overlaps),
                    second: overlaps.min() ?? 1
                )
            }
            .sorted { $0.tools < $1.tools }
            guard !rows.isEmpty else {
                return Assessment(.inconclusive)
            }
            let worst = rows.map(\.first).min() ?? 0
            return Assessment(
                worst >= 0.5 ? .holds : .fails,
                [
                    Measurement("worst mean overlap", worst),
                    Measurement("lowest pair", rows.map(\.second).min() ?? 0),
                ],
                evidence: rows.map { String(
                    format: "%d tools: mean overlap %.2f, lowest %.2f",
                    $0.tools,
                    $0.first,
                    $0.second
                ) }
            )
        }
    }

    // MARK: Large results

    public static func resultBounded(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S6",
            layer: .context,
            claim: "A 50–500 KB tool result reaches the model cut to its share of the window (≤ 25% of 4,096 tokens).",
            scripts: scripts
        ) { traces in
            let limit = Self.window.toolResultTokenLimit
            let rows = traces.map { trace in
                (trace.script.name, trace.turns.flatMap(\.steps).map(\.largestToolResultTokens).max() ?? 0)
            }
            let worst = rows.map(\.1).max() ?? 0
            return Assessment(
                worst <= limit ? .holds : .fails,
                [
                    Measurement("largest result sent", Double(worst), unit: "tokens"),
                    Measurement("limit", Double(limit), unit: "tokens"),
                ],
                evidence: rows.map { "\($0.0): largest result sent \($0.1) tokens" }
            )
        }
    }

    public static func resultsDontPileUp(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S7",
            layer: .cost,
            claim: "Old large results don't pile up: the request after the last result carries ≤ 1.25× the result tokens of the one after the first.",
            scripts: scripts
        ) { traces in
            let rows = traces.compactMap { trace -> ScriptFigure? in
                // Turn 2 is the question after the first result; the
                // last turn is the question after the last one.
                guard trace.turns.count >= 4,
                      let first = trace.turns[1].steps.last?.toolResultTokens,
                      let last = trace.turns.last?.steps.last?.toolResultTokens else {
                    return nil
                }
                return ScriptFigure(name: trace.script.name, first: Double(first), second: Double(last))
            }
            guard !rows.isEmpty else {
                return Assessment(.inconclusive)
            }
            guard rows.allSatisfy({ $0.first > 0 }) else {
                // Nothing to pile up because nothing carried over at
                // all: that is S9's finding, not a pass here.
                return Assessment(.inconclusive, evidence: ["no result reached the next turn; see S9"])
            }
            let growths = rows.map { $0.second / $0.first }
            let worst = growths.max() ?? 0
            return Assessment(
                worst <= 1.25 ? .holds : .fails,
                [Measurement("worst growth", worst, unit: "×")],
                evidence: zip(rows, growths).map { row, growth in
                    String(format: "%@: %.0f → %.0f result tokens (%.2f×)", row.name, row.first, row.second, growth)
                }
            )
        }
    }

    public static func resultSurvivesFollowUp(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S9",
            layer: .context,
            claim: "The question right after a large result can still see that result (cut down, not dropped).",
            scripts: scripts
        ) { traces in
            // Every second turn asks about the result the turn before
            // returned and calls nothing itself.
            let followUps = traces.flatMap { trace in
                trace.turns.filter { $0.index % 2 == 1 }.map { (trace.script.name, $0) }
            }
            let blind = followUps.filter { ($0.1.steps.last?.toolResultTokens ?? 0) == 0 }
            guard !followUps.isEmpty else {
                return Assessment(.inconclusive)
            }
            return Assessment(
                blind.isEmpty ? .holds : .fails,
                [Measurement("follow-ups that saw no result", Double(blind.count), unit: "of \(followUps.count)")],
                evidence: blind.prefix(4).map { name, turn in
                    "\(name) turn \(turn.index + 1): \(turn.steps.last?.messageCount ?? 0) messages sent, no tool result"
                }
            )
        }
    }

    public static func questionSurvivesResult(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S9b",
            layer: .context,
            claim: "The model answering from a large result still sees the question that asked for it.",
            scripts: scripts
        ) { traces in
            // Every first turn of a pair calls a tool; its last request
            // is the one the model answers from.
            let answering = traces.flatMap { trace in
                trace.turns.filter { $0.index.isMultiple(of: 2) && $0.steps.count > 1 }
                    .map { (trace.script.name, $0) }
            }
            guard !answering.isEmpty else {
                return Assessment(.inconclusive)
            }
            let lost = answering.filter { $0.1.steps.last?.latestUserText != $0.1.user }
            return Assessment(
                lost.isEmpty ? .holds : .fails,
                [Measurement("answers without the question", Double(lost.count), unit: "of \(answering.count)")],
                evidence: lost.prefix(4).map { name, turn in
                    "\(name) turn \(turn.index + 1): \(turn.steps.last?.messageCount ?? 0) messages sent, question gone"
                }
            )
        }
    }

    public static func historyHoldsDigests(_ scripts: [ConversationScript]) -> Hypothesis {
        Hypothesis(
            id: "S8",
            layer: .history,
            claim: "Saved history grows with the conversation, not the payload: a large result adds ≤ 8 KB to it.",
            scripts: scripts
        ) { traces in
            let limit = 8.0
            let rows = traces.map { trace -> ScriptFigure in
                var previous = 0
                var largest = 0
                for turn in trace.turns {
                    largest = max(largest, turn.savedBytes - previous)
                    previous = turn.savedBytes
                }
                return ScriptFigure(
                    name: trace.script.name,
                    first: Double(largest / 1024),
                    second: Double((trace.turns.last?.savedBytes ?? 0) / 1024)
                )
            }
            let worst = rows.map(\.first).max() ?? 0
            return Assessment(
                worst <= limit ? .holds : .fails,
                [
                    Measurement("largest growth in one turn", worst, unit: "KB"),
                    Measurement("largest saved history", rows.map(\.second).max() ?? 0, unit: "KB"),
                ],
                evidence: rows.map { "\($0.name): +\(Int($0.first)) KB in one turn, \(Int($0.second)) KB saved in all" }
            )
        }
    }

    // MARK: Internal

    /// A number pair measured on one surface size.
    struct SurfaceFigure {
        let tools: Int
        let first: Double
        let second: Double
    }

    /// A number pair measured on one script.
    struct ScriptFigure {
        let name: String
        let first: Double
        let second: Double
    }
}
