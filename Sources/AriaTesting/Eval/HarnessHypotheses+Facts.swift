import Aria
import Foundation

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
