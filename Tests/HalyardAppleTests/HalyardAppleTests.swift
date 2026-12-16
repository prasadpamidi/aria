#if os(iOS) || os(macOS) || os(watchOS) || os(tvOS) || os(visionOS)

    import XCTest
    @testable import Halyard
    @testable import HalyardApple

    /// Apple-platform tests for `HalyardApple`. These run on macOS CI (and on iOS
    /// simulators when explicitly invoked). They are gated by `#if` so the test
    /// target compiles cleanly on Linux even though it produces no executable
    /// tests there.
    final class HalyardAppleTests: XCTestCase {
        func testHalyardAppleVersionMatchesCore() {
            XCTAssertEqual(
                HalyardInfo.version,
                HalyardApple.version,
                "HalyardApple.version must track HalyardInfo.version exactly"
            )
        }
    }

#endif
