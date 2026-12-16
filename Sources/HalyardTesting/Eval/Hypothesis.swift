import Foundation
import Halyard

// MARK: - HarnessLayer

/// The part of the harness a hypothesis is about.
public enum HarnessLayer: String, Sendable, CaseIterable {
    case history
    case context
    case memory
    case recall
    case tools
    case cost
    case loop
    /// Needs a real device (thermal, memory, backgrounding). Declared
    /// so the catalog can name these; measured by an on-device runner.
    case device
}

// MARK: - Verdict

public enum Verdict: String, Sendable {
    /// The measured system has the property.
    case holds
    /// It does not.
    case fails
    /// The run could not decide: nothing to measure, or the scripts
    /// errored before reaching the point that matters.
    case inconclusive
}

// MARK: - Measurement

/// One number a hypothesis reports, with enough context to read it.
public struct Measurement: Sendable {
    // MARK: Lifecycle

    public init(_ name: String, _ value: Double, unit: String = "") {
        self.name = name
        self.value = value
        self.unit = unit
    }

    // MARK: Public

    public let name: String
    public let value: Double
    public let unit: String

    public var formatted: String {
        let number = self.value.rounded() == self.value
            ? String(Int(self.value))
            : String(format: "%.2f", self.value)
        return self.unit.isEmpty ? "\(self.name) \(number)" : "\(self.name) \(number) \(self.unit)"
    }
}

// MARK: - Assessment

/// What a hypothesis concluded from a set of traces.
public struct Assessment: Sendable {
    // MARK: Lifecycle

    public init(_ verdict: Verdict, _ measurements: [Measurement] = [], evidence: [String] = []) {
        self.verdict = verdict
        self.measurements = measurements
        self.evidence = evidence
    }

    // MARK: Public

    public let verdict: Verdict
    public let measurements: [Measurement]
    /// Short lines pointing at what decided the verdict.
    public let evidence: [String]
}

// MARK: - Hypothesis

/// A falsifiable claim about the harness, measured over scripted
/// conversations.
///
/// Claims are written as the property the harness *should* have
/// ("every message is saved exactly once"), so a verdict of `fails`
/// against today's code is a finding, and the same hypothesis turning
/// to `holds` is how a fix proves itself. Improvements that the
/// roadmap only proposes are tested the same way: run the hypothesis
/// against the baseline arm and the candidate arm and compare.
public struct Hypothesis: Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - id: Stable identifier; roadmap items use their code (R1, F2).
    ///   - layer: The part of the harness the claim is about.
    ///   - claim: One sentence a reader can check against the verdict.
    ///   - scripts: Conversations the claim is measured over.
    ///   - assess: Turns the traces of those scripts into a verdict.
    public init(
        id: String,
        layer: HarnessLayer,
        claim: String,
        scripts: [ConversationScript],
        assess: @escaping @Sendable ([ConversationTrace]) -> Assessment
    ) {
        self.id = id
        self.layer = layer
        self.claim = claim
        self.scripts = scripts
        self.assess = assess
    }

    // MARK: Public

    public let id: String
    public let layer: HarnessLayer
    public let claim: String
    public let scripts: [ConversationScript]
    public let assess: @Sendable ([ConversationTrace]) -> Assessment
}

// MARK: - HarnessArm

/// One harness configuration to test hypotheses against.
public struct HarnessArm: Sendable {
    // MARK: Lifecycle

    public init(
        _ label: String,
        makeSystem: @escaping @Sendable (ConversationScript) async -> ConversationSystem
    ) {
        self.label = label
        self.makeSystem = makeSystem
    }

    // MARK: Public

    public let label: String
    public let makeSystem: @Sendable (ConversationScript) async -> ConversationSystem
}

// MARK: - HypothesisResult

public struct HypothesisResult: Sendable {
    public let hypothesis: Hypothesis
    public let arm: String
    public let assessment: Assessment
}

// MARK: - HarnessEval

/// Runs a catalog of hypotheses against one or more arms.
///
/// Each script runs once per arm even when several hypotheses use it,
/// so a catalog can grow without its cost growing with it.
public struct HarnessEval: Sendable {
    // MARK: Lifecycle

    public init(hypotheses: [Hypothesis], options: ConversationRunOptions = ConversationRunOptions()) {
        self.hypotheses = hypotheses
        self.options = options
    }

    // MARK: Public

    public let hypotheses: [Hypothesis]
    public let options: ConversationRunOptions

    /// - Parameter onTrace: Called once per script run with the arm's
    ///   label and the trace, for reports that need more than verdicts
    ///   (the stress tier's token curves).
    public func run(
        arms: [HarnessArm],
        onTrace: (@Sendable (String, ConversationTrace) -> Void)? = nil
    ) async -> HarnessEvalReport {
        var results: [HypothesisResult] = []
        for arm in arms {
            var traces: [String: ConversationTrace] = [:]
            for hypothesis in self.hypotheses {
                var selected: [ConversationTrace] = []
                for script in hypothesis.scripts {
                    if let cached = traces[script.name] {
                        selected.append(cached)
                        continue
                    }
                    let system = await arm.makeSystem(script)
                    let trace = await ConversationRunner.run(script, system: system, options: self.options)
                    onTrace?(arm.label, trace)
                    traces[script.name] = trace
                    selected.append(trace)
                }
                results.append(HypothesisResult(
                    hypothesis: hypothesis,
                    arm: arm.label,
                    assessment: hypothesis.assess(selected)
                ))
            }
        }
        return HarnessEvalReport(arms: arms.map(\.label), results: results)
    }
}

// MARK: - HarnessEvalReport

public struct HarnessEvalReport: Sendable {
    // MARK: Public

    public let arms: [String]
    public let results: [HypothesisResult]

    public func result(_ id: String, arm: String) -> HypothesisResult? {
        self.results.first { $0.hypothesis.id == id && $0.arm == arm }
    }

    /// A Markdown table, one row per hypothesis and a column per arm,
    /// followed by the measurements and evidence behind each cell.
    public func markdown() -> String {
        var lines = ["| Id | Layer | Claim | " + self.arms.joined(separator: " | ") + " |"]
        lines.append("| --- | --- | --- | " + self.arms.map { _ in "---" }.joined(separator: " | ") + " |")
        for id in self.hypothesisIds {
            guard let first = self.results.first(where: { $0.hypothesis.id == id }) else {
                continue
            }
            let cells = self.arms.map { arm in
                self.result(id, arm: arm).map(\.assessment.verdict.rawValue) ?? "-"
            }
            lines.append(
                "| \(id) | \(first.hypothesis.layer.rawValue) | \(first.hypothesis.claim) | "
                    + cells.joined(separator: " | ") + " |"
            )
        }
        lines.append("")
        for result in self.results {
            let numbers = result.assessment.measurements.map(\.formatted).joined(separator: " · ")
            let verdict = result.assessment.verdict.rawValue
            lines.append("- **\(result.hypothesis.id) / \(result.arm)**: \(verdict). \(numbers)")
            for line in result.assessment.evidence.prefix(4) {
                lines.append("  - \(line)")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Private

    private var hypothesisIds: [String] {
        var seen: Set<String> = []
        return self.results.map(\.hypothesis.id).filter { seen.insert($0).inserted }
    }
}
