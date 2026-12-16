import Foundation
import Halyard

// MARK: - Audit (G5)

extension HarnessHypotheses {
    /// G5: every call leaves a row that says who allowed it and how it
    /// ended, and the rows export.
    public static let auditKeepsEveryCall = Hypothesis(
        id: "G5",
        layer: .loop,
        claim: "Every tool call of a 30-turn chat has one audit row with its decider, reason and outcome, "
            + "and a SessionBundle carrying the rows round-trips.",
        scripts: ConversationFixtures.auditedChat
    ) { traces in
        var tally = AuditTally()
        for trace in traces {
            tally.add(trace)
        }
        let holds = tally.expected > 0 && tally.rows == tally.expected && tally.duplicates == 0
            && tally.wrongOutcomes == 0 && tally.undecided == 0 && tally.roundTrips == traces.count
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement("calls with an audit row", Double(tally.rows), unit: "of \(tally.expected)"),
                Measurement("rows with no decider or reason", Double(tally.undecided)),
                Measurement("rows whose outcome is wrong", Double(tally.wrongOutcomes)),
                Measurement("duplicate rows", Double(tally.duplicates)),
                Measurement("bundles that round-trip", Double(tally.roundTrips), unit: "of \(traces.count)"),
            ]
        )
    }
}

// MARK: - AuditTally

/// What G5 counts across traces.
private struct AuditTally {
    var expected = 0
    var rows = 0
    var duplicates = 0
    var wrongOutcomes = 0
    var undecided = 0
    var roundTrips = 0

    mutating func add(_ trace: ConversationTrace) {
        var records: [ToolAuditRecord] = []
        for turn in trace.turns {
            self.expected += trace.script.turns[turn.index].calls.count
            records += turn.probe.auditRecords
        }
        self.rows += records.count
        self.duplicates += records.count - Set(records.map(\.callId)).count
        self.undecided += records.filter(\.decision.reason.isEmpty).count
        self.wrongOutcomes += records.filter { record in
            ConversationFixtures.auditOutcomes[record.toolName].map { $0 != record.outcome } ?? true
        }.count
        guard !records.isEmpty else {
            return
        }
        let bundle = SessionBundle(id: trace.script.name, createdAt: Date(timeIntervalSince1970: 0))
            .including(toolAudit: records)
        if let data = try? JSONEncoder().encode(bundle),
           let decoded = try? JSONDecoder().decode(SessionBundle.self, from: data),
           decoded == bundle {
            self.roundTrips += 1
        }
    }
}
