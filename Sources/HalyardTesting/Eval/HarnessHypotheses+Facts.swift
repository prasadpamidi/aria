import Foundation
import Halyard

// MARK: - Facts that change (F2b)

extension HarnessHypotheses {
    /// F2b: replacing a changed fact must not reach further than the
    /// change. A friend's move replaces the friend's address, not the
    /// user's, and a second allergy is a second fact, not a new value
    /// for the first.
    public static let changeReplacesOnlyItsFact = Hypothesis(
        id: "F2b",
        layer: .memory,
        claim: "A move replaces only that person's old address; other people's facts and facts that hold "
            + "several values (two allergies) stay.",
        scripts: [ConversationFixtures.factsThatChange]
    ) { traces in
        guard let memories = traces.first?.turns.last?.memories, !memories.isEmpty else {
            return Assessment(.inconclusive, evidence: ["memory is empty: nothing was stored to update"])
        }
        let current = ["austin", "boston", "peanuts", "shellfish"]
        let replaced = ["dublin", "denver"]
        let has = { (word: String) in memories.contains { $0.localizedCaseInsensitiveContains(word) } }
        let missing = current.filter { !has($0) }
        let stale = replaced.filter(has)
        return Assessment(
            missing.isEmpty && stale.isEmpty ? .holds : .fails,
            [
                Measurement("current facts kept", Double(current.count - missing.count), unit: "of \(current.count)"),
                Measurement("old values left", Double(stale.count), unit: "of \(replaced.count)"),
            ],
            evidence: ["missing: \(missing.joined(separator: ", "))", "stale: \(stale.joined(separator: ", "))"]
                + memories.sorted().prefix(6)
        )
    }
}

// MARK: - Facts on summary turns (M5c)

extension HarnessHypotheses {
    /// M5c: the hidden-call caps must not cost facts. A turn that
    /// summarizes and states two facts stays within two hidden calls and
    /// still keeps both facts.
    public static let factsSurviveHiddenCap = Hypothesis(
        id: "M5c",
        layer: .cost,
        claim: "A turn that summarizes and states two facts makes at most two hidden calls and still stores both facts.",
        scripts: [ConversationFixtures.factsOnSummaryTurns]
    ) { traces in
        guard let trace = traces.first, let memories = trace.turns.last?.memories, !memories.isEmpty else {
            return Assessment(.inconclusive, evidence: ["memory is empty: no extraction in this arm"])
        }
        let peak = trace.turns.map(\.auxiliaryCallCount).max() ?? 0
        let facts = ["vegetarian", "lisbon", "ana", "peanuts"]
        let kept = facts.filter { fact in memories.contains { $0.localizedCaseInsensitiveContains(fact) } }
        let summarized = trace.turns.filter { ($0.probe.auxiliaryCalls["summarize"] ?? 0) > 0 }.map { $0.index + 1 }
        return Assessment(
            peak <= 2 && kept.count == facts.count ? .holds : .fails,
            [
                Measurement("max hidden calls per turn", Double(peak)),
                Measurement("facts kept", Double(kept.count), unit: "of \(facts.count)"),
            ],
            evidence: ["summarized on turns \(summarized.map(String.init).joined(separator: ", "))"]
                + trace.turns.filter { $0.auxiliaryCallCount > 1 }.map { turn in
                    "turn \(turn.index + 1): " + turn.probe.auxiliaryCalls.sorted { $0.key < $1.key }
                        .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
                }
        )
    }
}
