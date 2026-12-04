import XCTest
@testable import ADultingHD

final class AchievementTests: XCTestCase {
    private func profile(totalXP: Int = 0, streak: Int = 0, longestStreak: Int = 0, completed: Int = 0) -> UserProfile {
        var profile = UserProfile()
        profile.totalXP = totalXP
        profile.currentStreak = streak
        profile.longestStreak = longestStreak
        profile.totalTasksCompleted = completed
        return profile
    }

    private func achievement(_ id: String) throws -> Achievement {
        try XCTUnwrap(allAchievements.first { $0.id == id })
    }

    func testEveryAchievementHasFlavorTextAndATarget() {
        for achievement in allAchievements {
            XCTAssertFalse(achievement.flavorText.isEmpty, "\(achievement.name) needs flavor text")
            XCTAssertGreaterThan(achievement.targetValue, 0, "\(achievement.name) needs a positive target")
        }
    }

    func testTaskCountProgress() throws {
        let halfCentury = try achievement("fifty_tasks")
        let player = profile(totalXP: 500, completed: 25)
        XCTAssertEqual(halfCentury.currentProgress(profile: player, completions: []), 25)
        XCTAssertEqual(halfCentury.progressFraction(player, []), 0.5, accuracy: 0.01)
    }

    func testStreakProgressUsesTheLongerStreak() throws {
        let weekWarrior = try achievement("streak_7")
        XCTAssertEqual(weekWarrior.currentProgress(profile: profile(streak: 5, longestStreak: 10), completions: []), 10)
    }

    func testXPProgressCapsAtOne() throws {
        let xpCollector = try achievement("xp_1000")
        XCTAssertEqual(xpCollector.progressFraction(profile(totalXP: 750), []), 0.75, accuracy: 0.01)
        XCTAssertEqual(xpCollector.progressFraction(profile(totalXP: 2000), []), 1.0, accuracy: 0.01)
    }

    func testFiveInADayCountsTodaysCompletions() throws {
        let productive = try achievement("five_in_day")
        let today = Calendar.current.startOfDay(for: Date())
        let completions = (0..<3).map { _ in TestFixtures.completion(at: today) }
        XCTAssertEqual(productive.currentProgress(profile: profile(), completions: completions), 3)
    }
}
