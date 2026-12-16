import XCTest
@testable import Halyard
@testable import HalyardTesting

/// Smoke tests for the core target. These run on Linux and Apple platforms
/// alike — they must not depend on any Apple framework.
final class HalyardTests: XCTestCase {
    func testHalyardVersionIsNotEmpty() {
        XCTAssertFalse(HalyardInfo.version.isEmpty, "HalyardInfo.version should be set")
    }

    func testHalyardTestingVersionMatchesCore() {
        XCTAssertEqual(
            HalyardInfo.version,
            HalyardTesting.version,
            "HalyardTesting.version must track HalyardInfo.version exactly"
        )
    }
}
