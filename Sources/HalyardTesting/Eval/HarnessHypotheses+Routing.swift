import Foundation
import Halyard

// MARK: - Routing (A3)

extension HarnessHypotheses {
    /// A3: each turn runs where the device and its size say, and a turn
    /// that outgrew 4K is sent whole to the larger model instead of being
    /// cut down.
    public static let turnsRouteByConditionsAndSize = Hypothesis(
        id: "A3",
        layer: .context,
        claim: "With Private Cloud Compute available, hot, Low Power, critical and too-large turns run there "
            + "and offline and small cool turns on device; no request exceeds its model's window, and a turn "
            + "routed for size sends every earlier user message verbatim.",
        scripts: ConversationFixtures.routedTurns
    ) { traces in
        var expected = 0
        var onTier = 0
        var over = 0
        var missing = 0
        var evidence: [String] = []
        for trace in traces {
            let serverWindow = trace.script.serverModelWindow ?? 4096
            for turn in trace.turns {
                let scripted = trace.script.turns[turn.index]
                let tier = turn.probe.routedTiers.first ?? .onDevice
                if let wanted = scripted.expectsTier {
                    expected += 1
                    if tier == wanted {
                        onTier += 1
                    } else if evidence.count < 4 {
                        evidence.append("turn \(turn.index + 1): \(tier.rawValue), wanted \(wanted.rawValue)")
                    }
                }
                let window = tier == .onDevice ? 4096 : serverWindow
                over += turn.steps.count(where: { $0.totalTokens > window })
                // Turns that need the larger model only for their size.
                guard scripted.expectsTier == .privateCloud, (scripted.conditions ?? .normal) == .normal,
                      let request = turn.steps.first?.requestText else {
                    continue
                }
                missing += trace.script.turns.prefix(turn.index)
                    .count { !request.contains(String($0.user.prefix(60))) }
            }
        }
        return Assessment(
            onTier == expected && over == 0 && missing == 0 && expected > 0 ? .holds : .fails,
            [
                Measurement("turns on the expected model", Double(onTier), unit: "of \(expected)"),
                Measurement("requests over their model's window", Double(over)),
                Measurement("earlier user messages left out of turns too large for 4K", Double(missing)),
            ],
            evidence: evidence
        )
    }
}
