import Halyard
@testable import HalyardTesting
import Foundation
import Testing

// MARK: - BackgroundEvalTests

/// H3: the app goes to the background at every point of a tool turn.
/// Set `HALYARD_BACKGROUND_REPORT` to keep the Markdown.
@Suite("H3: backgrounding loses and replays nothing")
struct BackgroundEvalTests {
    @Test("Today fails H3; a session that suspends and wakes holds it")
    func backgroundingVerdicts() async throws {
        let (markdown, verdicts) = await BackgroundEval.report()
        print(markdown)
        if let path = ProcessInfo.processInfo.environment["HALYARD_BACKGROUND_REPORT"] {
            try markdown.write(toFile: path, atomically: true, encoding: .utf8)
        }
        #expect(verdicts[.today]?.verdict == .fails)
        #expect(verdicts[.suspend]?.verdict == .holds, "\(verdicts[.suspend]?.evidence ?? [])")
    }
}
