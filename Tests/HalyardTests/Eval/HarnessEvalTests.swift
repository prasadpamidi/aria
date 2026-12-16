import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - HarnessEvalTests

@Suite("Harness eval")
struct HarnessEvalTests {
    // MARK: The eval itself

    /// If the control arm loses history, the runner is wrong, not the
    /// harness: it has nothing that reshapes messages.
    @Test("Control arm saves every message, so the history check is sound")
    func controlArmIsIntact() async {
        let system = ReferenceStack.system(.bare)
        let trace = await ConversationRunner.run(ConversationFixtures.longChat, system: system)
        #expect(trace.turns.count == 20)
        #expect(trace.turns.allSatisfy { $0.error == nil })
        #expect(trace.finalHistory.isIntact, "missing: \(trace.finalHistory.missing.prefix(3))")
    }

    @Test("Runner measures tool definitions and results on each request")
    func runnerMeasuresToolCost() async {
        let system = ReferenceStack.system(.bare)
        let trace = await ConversationRunner.run(ConversationFixtures.toolHeavy, system: system)
        let first = try? #require(trace.turns.first?.steps.last)
        #expect((first?.toolDefinitionTokens ?? 0) > 0)
        #expect((first?.toolResultTokens ?? 0) > 0)
        // Bare arm keeps every result, so the last request carries the most.
        let results = trace.turns.compactMap { $0.steps.last?.toolResultTokens }
        #expect(results.last ?? 0 > results.first ?? 0)
    }

    @Test("Turn expectations are checked against what the probe saw")
    func expectationsAreChecked() async {
        let script = ConversationScript(
            name: "expectations",
            tools: [],
            turns: [ConversationTurn("hello", expect: TurnExpectation(factsProposed: ["anything"]))]
        )
        let trace = await ConversationRunner.run(script, system: ReferenceStack.system(.bare))
        #expect(trace.turns.first?.expectationFailures == ["fact not proposed: anything"])
    }

    // MARK: Doubles

    @Test("Pattern extractor recognizes first-person facts and skips chatter")
    func patternExtractor() {
        #expect(PatternFactExtractor.extract("I'm vegetarian, by the way") == ["user is vegetarian"])
        #expect(PatternFactExtractor.extract("Actually I moved to Austin last week") == ["user lives in austin"])
        #expect(PatternFactExtractor.extract("I live in Dublin, CA") == ["user lives in dublin ca"])
        #expect(PatternFactExtractor.extract("I'm not sure what to cook tonight").isEmpty)
        #expect(PatternFactExtractor.extract("What is 17 times 23?").isEmpty)
    }

    @Test("Bag-of-words embedder scores shared vocabulary above unrelated text")
    func bagOfWords() async throws {
        let embedder = BagOfWordsEmbedder()
        let vectors = try await embedder.embed(["user lives in austin", "where do I live", "17 times 23"])
        func cosine(_ lhs: [Float], _ rhs: [Float]) -> Float {
            zip(lhs, rhs).reduce(0) { $0 + $1.0 * $1.1 }
        }
        #expect(cosine(vectors[0], vectors[1]) > cosine(vectors[0], vectors[2]))
    }

    // MARK: Baseline

    /// Runs the whole catalog against three arms and prints the table.
    ///
    /// Asserts only what must be true for the numbers to mean
    /// anything; the verdicts themselves are the output. Set
    /// `HALYARD_EVAL_REPORT` to a file path to keep the Markdown.
    @Test("Baseline: hypothesis catalog across control, today, and candidate fixes")
    func baseline() async throws {
        let report = await HarnessEval(hypotheses: HarnessHypotheses.all).run(arms: Self.arms)
        let markdown = report.markdown()
        print(markdown)
        if let path = ProcessInfo.processInfo.environment["HALYARD_EVAL_REPORT"] {
            try markdown.write(toFile: path, atomically: true, encoding: .utf8)
        }
        #expect(report.results.count == HarnessHypotheses.all.count * Self.arms.count)
        #expect(report.result("R1", arm: "control")?.assessment.verdict == .holds)
        // R1 is fixed in Halyard: every arm, not just control, must keep
        // history intact and keep injected context out of it (control
        // injects nothing, so R1b is inconclusive there).
        for arm in Self.arms.map(\.label) {
            #expect(report.result("R1", arm: arm)?.assessment.verdict == .holds, "R1 on \(arm)")
            #expect(report.result("R1b", arm: arm)?.assessment.verdict != .fails, "R1b on \(arm)")
        }
        // F1 is fixed in Halyard: every arm that extracts does it once a
        // turn and proposes what the user stated.
        for arm in ["avyra-today", "avyra+fixes"] {
            #expect(report.result("F1", arm: arm)?.assessment.verdict == .holds, "F1 on \(arm)")
            #expect(report.result("F1b", arm: arm)?.assessment.verdict == .holds, "F1b on \(arm)")
        }
        // R2 is fixed in Halyard: a made-up tool name never ends the turn.
        // R6b: reusing and extending summaries never drops a message.
        for arm in Self.arms.map(\.label) {
            #expect(report.result("R2", arm: arm)?.assessment.verdict == .holds, "R2 on \(arm)")
            #expect(report.result("R6b", arm: arm)?.assessment.verdict == .holds, "R6b on \(arm)")
        }
        // R6 is fixed in Halyard once the app shares one summary cache
        // across sends; avyra-today doesn't yet.
        #expect(report.result("R6", arm: "avyra+fixes")?.assessment.verdict == .holds)
        // A1: a calibrated counter tracks the model's own count.
        #expect(report.result("A1b", arm: "avyra+fixes")?.assessment.verdict == .holds)
        // A2: a server model outage falls back on device without
        // running a tool twice.
        #expect(report.result("A2", arm: "avyra+fixes")?.assessment.verdict == .holds)
        // A3: turns run where conditions and size say.
        #expect(report.result("A3", arm: "avyra+fixes")?.assessment.verdict == .holds)
    }

    /// H1: the whole catalog run on one long-lived `Session` per
    /// script gives the verdict the per-send agent gives, except where a
    /// session is meant to differ: it keeps the summary cache without
    /// being handed one (R6), so its requests also extend the last one
    /// more often (H2). Set `HALYARD_SESSION_REPORT` to keep the
    /// side-by-side Markdown.
    @Test("H1: every verdict is the same on a Session")
    func sessionVerdictsMatch() async throws {
        let pairs = [
            ("control", "control on session"),
            ("avyra-today", "avyra-today on session"),
            ("avyra+fixes", "avyra+fixes on session"),
        ]
        let arms = Self.arms + [
            ReferenceStack.sessionArm("control on session", .bare),
            ReferenceStack.sessionArm("avyra-today on session", .avyraDefaults),
            ReferenceStack.sessionArm("avyra+fixes on session", Self.fixes),
        ]
        let report = await HarnessEval(hypotheses: HarnessHypotheses.all).run(arms: arms)
        var lines = ["| Hypothesis | Arm | Per send | On session |", "|---|---|---|---|"]
        var moved: [String: [String]] = [:]
        // G7c times a redaction against a wall-clock budget; under a
        // parallel `swift test` it can miss on one arm and not the
        // other, which says nothing about sessions.
        let timed: Set = ["G7c"]
        for hypothesis in HarnessHypotheses.all where !timed.contains(hypothesis.id) {
            for (perSend, onSession) in pairs {
                let before = report.result(hypothesis.id, arm: perSend)?.assessment.verdict
                let after = report.result(hypothesis.id, arm: onSession)?.assessment.verdict
                lines.append("| \(hypothesis.id) | \(perSend) | \(before?.rawValue ?? "-") | \(after?.rawValue ?? "-") |")
                if before != after {
                    moved[perSend, default: []].append("\(hypothesis.id): \(before?.rawValue ?? "-") -> \(after?.rawValue ?? "-")")
                }
            }
        }
        let summary = pairs.map { "- **\($0.0)**: " + (moved[$0.0]?.joined(separator: ", ") ?? "no verdict moved") }
        let markdown = (summary + [""] + lines).joined(separator: "\n")
        print(markdown)
        if let path = ProcessInfo.processInfo.environment["HALYARD_SESSION_REPORT"] {
            try markdown.write(toFile: path, atomically: true, encoding: .utf8)
        }
        #expect(moved["control"] == nil, "control: \(moved["control"] ?? [])")
        #expect(moved["avyra+fixes"] == nil, "avyra+fixes: \(moved["avyra+fixes"] ?? [])")
        // avyra-today hands no cache across sends; its session keeps one,
        // so summaries are extended (R6) and most requests extend the
        // last one (H2).
        #expect(Set(moved["avyra-today"] ?? []) == ["R6: fails -> holds", "H2: fails -> holds", "M5: fails -> holds"])
    }

    // MARK: Internal

    static let fixes = ReferenceStackConfiguration.avyraWithFixes

    static let arms: [HarnessArm] = [
        ReferenceStack.arm("control", .bare),
        ReferenceStack.arm("avyra-today", .avyraDefaults),
        ReferenceStack.arm("avyra+fixes", Self.fixes),
    ]
}
