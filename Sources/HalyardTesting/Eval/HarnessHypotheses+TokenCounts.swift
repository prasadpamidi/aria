import Foundation
import Halyard

// MARK: - Real token counts (A1)

extension HarnessHypotheses {
    /// Requests the calibration may learn from before its estimates are
    /// held to the bound.
    public static let calibrationWarmUp = 3

    /// A1b: the assembler budgets in the model's tokens, not a guess.
    public static let estimatesTrackModel = Hypothesis(
        id: "A1b",
        layer: .context,
        claim: "After its first three requests, the assembler's estimate of every request is within 15% "
            + "of the model's own count, and no request needs more than the window less the reply reserve.",
        scripts: ConversationFixtures.realTokenCounts
    ) { traces in
        let tally = Self.estimateErrors(traces)
        guard !tally.errors.isEmpty else {
            return Assessment(.fails, [], evidence: ["no request had an estimate: the stack has no assembler"])
        }
        let sorted = tally.errors.sorted()
        let worst = sorted.last ?? 0
        return Assessment(
            worst <= 0.15 && tally.overWindow == 0 ? .holds : .fails,
            [
                Measurement("worst estimate error", worst * 100, unit: "%"),
                Measurement("median estimate error", sorted[sorted.count / 2] * 100, unit: "%"),
                Measurement("worst under-count", tally.worstUnderCount * 100, unit: "%"),
                Measurement("requests over window less reply", Double(tally.overWindow)),
            ],
            evidence: tally.evidence
        )
    }

    /// Each request's |estimate − model| ÷ model after the warm-up,
    /// and the requests the model counted over 4,096 less 768.
    private static func estimateErrors(
        _ traces: [ConversationTrace]
    ) -> EstimateErrors {
        var errors: [Double] = []
        var worstUnder = 0.0
        var overWindow = 0
        var evidence: [String] = []
        for trace in traces {
            var seen = 0
            for turn in trace.turns {
                let estimates = turn.probe.allocations.map(\.totalTokens)
                for (position, step) in turn.steps.enumerated() {
                    guard let real = step.modelTokens else {
                        continue
                    }
                    if real > 4096 - 768 {
                        overWindow += 1
                    }
                    seen += 1
                    guard seen > Self.calibrationWarmUp, position < estimates.count else {
                        continue
                    }
                    let error = abs(Double(estimates[position] - real)) / Double(real)
                    errors.append(error)
                    if estimates[position] < real {
                        worstUnder = max(worstUnder, error)
                    }
                    if error > 0.15, evidence.count < 4 {
                        evidence
                            .append("turn \(turn.index + 1): estimated \(estimates[position]), model counted \(real)")
                    }
                }
            }
        }
        return EstimateErrors(errors: errors, worstUnderCount: worstUnder, overWindow: overWindow, evidence: evidence)
    }
}

// MARK: - EstimateErrors

/// What A1b measured across a run's requests.
struct EstimateErrors {
    let errors: [Double]
    /// The largest miss where the estimate was below the model's count:
    /// the direction that overflows.
    let worstUnderCount: Double
    let overWindow: Int
    let evidence: [String]
}
