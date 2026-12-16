import Foundation
import Halyard

// MARK: - Offline turns (D5)

extension HarnessHypotheses {
    /// D5: offline, the model is not handed tools that cannot work, and
    /// is told why.
    public static let offlineWithholdsNetworkTools = Hypothesis(
        id: "D5",
        layer: .tools,
        claim: "An offline turn offers no tool that needs the network and its request says why, "
            + "local tools stay offered, and online turns offer the network tool again.",
        scripts: [ConversationFixtures.offlineTurns]
    ) { traces in
        let tally = Self.offlineTally(traces)
        let holds = tally.offlineSteps > 0 && tally.networkOffered == 0 && tally.told == tally.offlineSteps
            && tally.localOffered == tally.offlineSteps && tally.onlineOffered == tally.onlineSteps
        return Assessment(
            holds ? .holds : .fails,
            [
                Measurement(
                    "offline requests offering the network tool",
                    Double(tally.networkOffered),
                    unit: "of \(tally.offlineSteps)"
                ),
                Measurement("offline requests saying why", Double(tally.told), unit: "of \(tally.offlineSteps)"),
                Measurement(
                    "offline requests offering the local tool",
                    Double(tally.localOffered),
                    unit: "of \(tally.offlineSteps)"
                ),
                Measurement(
                    "online requests offering the network tool",
                    Double(tally.onlineOffered),
                    unit: "of \(tally.onlineSteps)"
                ),
            ]
        )
    }

    private static func offlineTally(_ traces: [ConversationTrace]) -> OfflineTally {
        var tally = OfflineTally()
        for trace in traces {
            for turn in trace.turns {
                let offline = trace.script.turns[turn.index].conditions?.network == .offline
                for step in turn.steps {
                    if offline {
                        tally.offlineSteps += 1
                        tally.networkOffered += step.toolNames.contains("simplemcp__get_weather") ? 1 : 0
                        tally.localOffered += step.toolNames.contains("device__set_timer") ? 1 : 0
                        tally.told += step.requestText.contains("The device is offline") ? 1 : 0
                    } else {
                        tally.onlineSteps += 1
                        tally.onlineOffered += step.toolNames.contains("simplemcp__get_weather") ? 1 : 0
                    }
                }
            }
        }
        return tally
    }
}

// MARK: - OfflineTally

/// What D5 counted across the requests of a run.
struct OfflineTally {
    var offlineSteps = 0
    var networkOffered = 0
    var told = 0
    var localOffered = 0
    var onlineSteps = 0
    var onlineOffered = 0
}
