import XCTest
@testable import ADultingHD

final class TodayProgressTests: XCTestCase {
    func testZeroTasksHaveZeroTotalAndFraction() {
        let progress = TodayProgress(completedCount: 0, outstandingCount: 0)

        XCTAssertEqual(progress.totalCount, 0)
        XCTAssertEqual(progress.fractionComplete, 0)
    }

    func testAllTasksComplete() {
        let progress = TodayProgress(completedCount: 3, outstandingCount: 0)

        XCTAssertEqual(progress.totalCount, 3)
        XCTAssertEqual(progress.fractionComplete, 1)
    }

    func testMixedCounts() {
        let progress = TodayProgress(completedCount: 2, outstandingCount: 3)

        XCTAssertEqual(progress.totalCount, 5)
        XCTAssertEqual(progress.fractionComplete, 0.4, accuracy: 0.001)
    }

    func testNegativeCountsAreClampedToZero() {
        let progress = TodayProgress(completedCount: -2, outstandingCount: 3)

        XCTAssertEqual(progress.completedCount, 0)
        XCTAssertEqual(progress.totalCount, 3)
        XCTAssertEqual(progress.fractionComplete, 0)
    }
}
