import Halyard
import HalyardTesting
import Foundation
import Testing

// MARK: - StressEvalTests

@Suite("Harness eval: stress tier")
struct StressEvalTests {
    // MARK: Generators

    @Test("Long chat plants facts early, changes the city twice, and ends on a location probe")
    func longChatShape() {
        let script = StressFixtures.longChat(turns: 200)
        #expect(script.turns.count == 200)
        #expect(script.turns[1].expect.factsProposed == ["sam"])
        #expect(script.turns[2].expect.factsProposed == ["dublin"])
        #expect(script.turns[80].expect.factsProposed == ["austin"])
        #expect(script.turns[150].expect.factsProposed == ["denver"])
        let last = script.turns[199]
        #expect(last.user == StressFixtures.Probe.location)
        #expect(last.expect.recalled == ["denver"])
        #expect(Set(last.expect.notRecalled) == ["dublin", "austin"])
        let probes = script.turns.filter { !$0.expect.recalled.isEmpty }
        #expect(probes.count >= 9)
        #expect(script.turns.contains { !$0.calls.isEmpty })
    }

    @Test("Planted statements are facts to the extractor; probes and filler are not")
    func plantsAreExtractable() {
        let script = StressFixtures.longChat(turns: 200)
        let facts = script.turns.flatMap { PatternFactExtractor.extract($0.user) }
        #expect(Set(facts) == [
            "user's name is sam", "user lives in dublin", "user is allergic to peanuts",
            "user lives in austin", "user lives in denver",
        ])
    }

    @Test("Simulated MCP server has unique, overlapping names, and every size holds the script's tools")
    func mcpServerShape() {
        let large = StressFixtures.mcpServer(toolCount: 200)
        let names = large.map(\.definition.name)
        #expect(names.count == 200)
        #expect(Set(names).count == 200)
        #expect(names.contains("hub__github_search_issues"))
        #expect(names.contains("hub__jira_search_issues"))
        #expect(names.contains("hub__linear_search_issues"))
        let small = Set(StressFixtures.mcpServer(toolCount: 50).map(\.definition.name))
        let needed = StressFixtures.manyToolsChat(toolCount: 50).turns.flatMap(\.calls).map(\.name)
        #expect(needed.allSatisfy(small.contains), "missing: \(needed.filter { !small.contains($0) })")
        #expect(StressFixtures.manyToolsEpisodes.count == StressFixtures.manyToolsChat(toolCount: 50).turns.count)
    }

    @Test("Large results are about the size asked for")
    func largeResultSize() throws {
        for kilobytes in [50, 500] {
            for tool in StressFixtures.largeResultTools(kilobytes: kilobytes) {
                let bytes = try tool.output.canonicalData().count
                let target = kilobytes * 1024
                #expect(bytes > target * 3 / 4 && bytes < target * 5 / 4, "\(tool.definition.name): \(bytes) bytes")
            }
        }
    }

    // MARK: Instruments

    @Test("History check counts duplicates and losses the same way at any size")
    func integrityCounts() {
        let integrity = HistoryIntegrity(
            expected: ["a", "b", "a", "c"],
            persisted: ["a", "b", "a", "a", "d"]
        )
        #expect(integrity.missing == ["c"])
        #expect(integrity.foreign == ["a", "d"])
        #expect(!integrity.isIntact)
        let lossy = HistoryIntegrity(expected: ["a", "b", "c"], persisted: ["a", "b", "d"])
        #expect(lossy.missing == ["c"] && lossy.foreign == ["d"] && lossy.inOrder)
        #expect(HistoryIntegrity(expected: ["a", "b"], persisted: ["b", "a"]).inOrder == false)
    }

    @Test("Checking history at intervals still catches the final state and loses nothing")
    func checkpointedRun() async {
        let script = StressFixtures.longChat(turns: 40)
        let trace = await ConversationRunner.run(
            script,
            system: ReferenceStack.system(.bare),
            options: ConversationRunOptions(historyCheckInterval: 15)
        )
        #expect(trace.turns.count == 40)
        #expect(trace.turns.filter(\.history.wasChecked).count == 3)
        #expect(trace.finalHistory.wasChecked)
        #expect(trace.finalHistory.isIntact)
        #expect(trace.turns.last?.savedMessageCount == trace.finalHistory.expected.count)
    }

    // MARK: Baseline

    /// Runs the stress catalog on the same arms as the main baseline.
    ///
    /// `HALYARD_STRESS_SCALE=full` runs the heavy tier (minutes; meant for
    /// a Mac through `fastlane harness_stress`), anything else the
    /// quick one. `HALYARD_STRESS_REPORT` keeps the Markdown.
    @Test("Stress baseline: scale hypotheses across control, today, and candidate fixes")
    func stressBaseline() async throws {
        let scale = StressScale.fromEnvironment
        let report = await StressEval(scale: scale).run(arms: HarnessEvalTests.arms)
        let markdown = report.markdown()
        print(markdown)
        if let path = ProcessInfo.processInfo.environment["HALYARD_STRESS_REPORT"] {
            try markdown.write(toFile: path, atomically: true, encoding: .utf8)
        }
        let catalog = StressHypotheses.all(scale)
        #expect(report.eval.results.count == catalog.count * HarnessEvalTests.arms.count)
        // R1 is fixed in Halyard, so no arm may lose history at any size.
        for arm in HarnessEvalTests.arms.map(\.label) {
            #expect(report.eval.result("S1", arm: arm)?.assessment.verdict == .holds, "S1 on \(arm)")
        }
        // The control sends everything, so it must overflow the window:
        // if it doesn't, the scenarios are too small to test anything.
        #expect(report.eval.result("S3", arm: "control")?.assessment.verdict == .fails)
        #expect(report.eval.result("T4", arm: "control")?.assessment.verdict == .fails)
    }
}
