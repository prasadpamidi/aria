import Foundation
import Halyard

// MARK: - ScaleProfile

/// The numbers behind one stress script on one arm: how request size,
/// saved history and the harness's own time change as the chat grows.
public struct ScaleProfile: Sendable {
    // MARK: Lifecycle

    public init(arm: String, trace: ConversationTrace) {
        let turns = trace.turns
        let steps = turns.flatMap(\.steps)
        let milliseconds = turns.map { Self.milliseconds($0.duration) }
        self.arm = arm
        self.script = trace.script.name
        self.turns = turns.count
        self.requests = steps.count
        self.tokensPerTenth = StressHypotheses.tenths(turns.map(StressHypotheses.requestTokens))
        self.peakRequestTokens = steps.map(\.totalTokens).max() ?? 0
        self.toolDefinitionTokens = StressHypotheses.mean(steps.map { Double($0.toolDefinitionTokens) })
        self.toolsOffered = StressHypotheses.mean(turns.map { Double($0.toolsOffered.count) })
        self.savedMessages = turns.last?.savedMessageCount ?? 0
        self.savedBytes = turns.last?.savedBytes ?? 0
        self.messagesLost = trace.finalHistory.missing.count
        self.millisecondsPerTenth = StressHypotheses.tenths(milliseconds)
        self.errors = turns.filter { $0.error != nil }.count
    }

    // MARK: Public

    public let arm: String
    public let script: String
    public let turns: Int
    public let requests: Int
    /// Mean tokens of each turn's last request, per tenth of the chat.
    public let tokensPerTenth: [Double]
    public let peakRequestTokens: Int
    /// Mean tokens of tool definitions per request.
    public let toolDefinitionTokens: Double
    /// Mean tools offered on a turn's first request.
    public let toolsOffered: Double
    public let savedMessages: Int
    public let savedBytes: Int
    public let messagesLost: Int
    /// Mean wall-clock milliseconds per turn, per tenth of the chat.
    /// With a scripted model this is the harness's own overhead.
    public let millisecondsPerTenth: [Double]
    public let errors: Int

    // MARK: Private

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
}

// MARK: - StressReport

public struct StressReport: Sendable {
    public let scale: StressScale
    public let eval: HarnessEvalReport
    public let profiles: [ScaleProfile]
    /// The process's memory high-water mark after the run; see
    /// `ProcessFootprint`.
    public let peakResidentBytes: Int?

    /// The hypothesis table, then a profile table per scenario kind.
    public func markdown() -> String {
        var lines = ["## Stress tier (\(self.scale.label))", ""]
        if let peak = self.peakResidentBytes {
            lines.append("Peak process memory: \(peak / 1_048_576) MB.")
            lines.append("")
        }
        lines.append(contentsOf: [self.eval.markdown(), ""])
        lines.append("### Scale profile")
        lines.append("")
        lines.append(
            "| Arm | Script | Turns | Tokens/request, 1st → last tenth | Peak | Tool defs | Tools offered "
                + "| Saved msgs | Saved KB | Lost | ms/turn, 1st → last tenth | Errors |"
        )
        lines.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
        for profile in self.profiles {
            let tokens = profile.tokensPerTenth
            let time = profile.millisecondsPerTenth
            lines.append(
                "| \(profile.arm) | \(profile.script) | \(profile.turns) "
                    + "| \(Int(tokens[0].rounded())) → \(Int(tokens[9].rounded())) "
                    + "| \(profile.peakRequestTokens) | \(Int(profile.toolDefinitionTokens.rounded())) "
                    + String(format: "| %.1f ", profile.toolsOffered)
                    + "| \(profile.savedMessages) | \(profile.savedBytes / 1024) | \(profile.messagesLost) "
                    + String(format: "| %.1f → %.1f ", time[0], time[9])
                    + "| \(profile.errors) |"
            )
        }
        lines.append("")
        lines.append("### Tokens per request by tenth of the chat")
        lines.append("")
        for profile in self.profiles where profile.script.hasPrefix("stress-chat") {
            let curve = profile.tokensPerTenth.map { String(Int($0.rounded())) }.joined(separator: " ")
            lines.append("- \(profile.arm) / \(profile.script): \(curve)")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - StressEval

/// Runs the stress catalog at one scale and keeps the profiles.
public struct StressEval: Sendable {
    // MARK: Lifecycle

    public init(scale: StressScale) {
        self.scale = scale
    }

    // MARK: Public

    public let scale: StressScale

    public func run(arms: [HarnessArm]) async -> StressReport {
        let collected = ProfileCollector()
        let eval = HarnessEval(
            hypotheses: StressHypotheses.all(self.scale),
            options: ConversationRunOptions(historyCheckInterval: self.scale.historyCheckInterval)
        )
        let report = await eval.run(arms: arms) { arm, trace in
            collected.add(ScaleProfile(arm: arm, trace: trace))
        }
        return StressReport(
            scale: self.scale,
            eval: report,
            profiles: collected.profiles,
            peakResidentBytes: ProcessFootprint.peakResidentBytes
        )
    }
}

// MARK: - ProfileCollector

private final class ProfileCollector: @unchecked Sendable {
    // MARK: Internal

    var profiles: [ScaleProfile] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.stored
    }

    func add(_ profile: ScaleProfile) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.stored.append(profile)
    }

    // MARK: Private

    private let lock = NSLock()
    private var stored: [ScaleProfile] = []
}
