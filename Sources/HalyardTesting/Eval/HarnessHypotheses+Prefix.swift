import Foundation
import Halyard

// MARK: - HarnessHypotheses + kept model sessions (H2)

extension HarnessHypotheses {
    /// H2: a turn's request starts with the whole previous request and
    /// its answer, so an on-device model session kept from the last turn
    /// could carry on from what it already read instead of reading the
    /// whole conversation again (prefill is most of a phone's latency and
    /// energy per turn).
    ///
    /// Anything that rewrites the early part of the request breaks the
    /// prefix: a recalled-memory block that moves to sit before each new
    /// user message, a summary that is extended, a window that slides
    /// one turn at a time. Foundation Models also folds every system
    /// message into one instructions entry, so a change to any of them
    /// changes the first entry.
    public static let requestsExtendPrevious = Hypothesis(
        id: "H2",
        layer: .cost,
        claim: "Most follow-up turns send the previous request and its answer unchanged, then the new message, so a kept model session could continue instead of re-reading.",
        scripts: [ConversationFixtures.longChat]
    ) { traces in
        var followUps = 0
        var extending = 0
        var evidence: [String] = []
        for trace in traces {
            for (previous, turn) in zip(trace.turns, trace.turns.dropFirst()) {
                guard let earlier = previous.steps.last?.requestText,
                      let current = turn.steps.first?.requestText,
                      previous.error == nil else {
                    continue
                }
                followUps += 1
                let continued = previous.answer.isEmpty ? earlier : earlier + "\n" + previous.answer
                if current.hasPrefix(continued) {
                    extending += 1
                } else if evidence.count < 4 {
                    evidence.append("turn \(turn.index + 1): " + Self.firstDifference(continued, current))
                }
            }
        }
        guard followUps > 0 else {
            return Assessment(.inconclusive)
        }
        let rate = Double(extending) / Double(followUps)
        return Assessment(
            rate >= 0.5 ? .holds : .fails,
            [
                Measurement("follow-ups that extend the last request", Double(extending), unit: "of \(followUps)"),
                Measurement("rate", rate * 100, unit: "%"),
            ],
            evidence: evidence
        )
    }

    /// Where `current` stops repeating `earlier`, in a few words.
    private static func firstDifference(_ earlier: String, _ current: String) -> String {
        let shared = zip(earlier, current).prefix { $0 == $1 }.count
        let line = earlier.prefix(shared).components(separatedBy: "\n").count
        let was = earlier.dropFirst(shared).prefix(40).replacingOccurrences(of: "\n", with: " / ")
        let now = current.dropFirst(shared).prefix(40).replacingOccurrences(of: "\n", with: " / ")
        return "differs at line \(line): was \"\(was)\", now \"\(now)\""
    }
}
