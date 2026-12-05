import XCTest
@testable import ADultingHD

final class CelebrationTypeTests: XCTestCase {
    func testTitles() {
        XCTAssertEqual(CelebrationType.levelUp(5).title, "Level 5!")
        XCTAssertEqual(CelebrationType.achievement("First Steps").title, "First Steps")
        XCTAssertEqual(CelebrationType.streakMilestone(7).title, "7-Day Streak!")
        XCTAssertEqual(CelebrationType.taskComplete(xp: 25).title, "+25 XP")
    }

    func testOnlyAPlainCompletionIsAToast() {
        XCTAssertFalse(CelebrationType.levelUp(5).isToast)
        XCTAssertFalse(CelebrationType.achievement("Test").isToast)
        XCTAssertFalse(CelebrationType.streakMilestone(7).isToast)
        XCTAssertTrue(CelebrationType.taskComplete(xp: 10).isToast)
    }
}
