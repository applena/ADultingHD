import XCTest
@testable import ADultingHD

final class HouseholdActivityDetectorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func member(_ name: String, xp: Int, achievements: [String] = []) -> UserProfile {
        var profile = UserProfile()
        profile.name = name
        profile.totalXP = xp
        profile.unlockedAchievements = achievements
        return profile
    }

    private func events(_ activities: [HouseholdActivity]) -> [String] {
        activities.map { activity in
            switch activity.event {
            case .joinedHousehold: "\(activity.profileName) joined"
            case .completedTask(let name, let xp): "\(activity.profileName) did \(name) +\(xp)"
            case .leveledUp(let level): "\(activity.profileName) level \(level)"
            case .achievementUnlocked(let name): "\(activity.profileName) unlocked \(name)"
            case .achievementsUnlocked(let count): "\(activity.profileName) unlocked \(count) achievements"
            case .passedYou(let rank): "\(activity.profileName) passed you, now #\(rank)"
            }
        }
    }

    func testAloneThereIsNothingToReport() {
        let me = member("Me", xp: 10)
        let result = HouseholdActivityDetector.activities(
            before: .init(profiles: [], completionIDs: [], rank: nil),
            members: [me], leaderboard: [me], completions: [], currentUser: me, now: now
        )
        XCTAssertTrue(result.isEmpty)
    }

    func testJoinLevelUpAchievementAndCompletion() {
        let me = member("Me", xp: 500)
        let alexBefore = member("Alex", xp: 90)
        var alexNow = alexBefore
        alexNow.totalXP = 120
        alexNow.unlockedAchievements = ["first_task"]
        let sam = member("Sam", xp: 0)
        let completion = TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Dishes", completedAt: now,
            xpEarned: 30, streakBonus: 0, notes: nil, profileId: alexNow.id
        )

        let result = HouseholdActivityDetector.activities(
            before: .init(profiles: [me, alexBefore], completionIDs: [], rank: 1),
            members: [me, alexNow, sam], leaderboard: [me, alexNow, sam],
            completions: [completion], currentUser: me, now: now
        )

        XCTAssertEqual(events(result).sorted(), [
            "Alex did Dishes +30", "Alex level 1", "Alex unlocked First Steps", "Sam joined",
        ].sorted())
    }

    func testSomeoneWhoWasBehindPassesYou() {
        let me = member("Me", xp: 200)
        let alexBefore = member("Alex", xp: 150)
        var alexNow = alexBefore
        alexNow.totalXP = 260

        let result = HouseholdActivityDetector.activities(
            before: .init(profiles: [me, alexBefore], completionIDs: [], rank: 1),
            members: [me, alexNow], leaderboard: [alexNow, me],
            completions: [], currentUser: me, now: now
        )

        XCTAssertEqual(events(result), ["Alex passed you, now #2"])
    }

    func testMultipleNewAchievementsCoalesceIntoSingleEvent() {
        let me = member("Me", xp: 500)
        let alexBefore = member("Alex", xp: 90, achievements: ["first_task"])
        var alexNow = alexBefore
        alexNow.totalXP = 120
        alexNow.unlockedAchievements = [
            "first_task", "tasks_50", "tasks_100", "streak_7", "level_5",
        ]
        let completion = TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Vacuum", completedAt: now,
            xpEarned: 30, streakBonus: 0, notes: nil, profileId: alexNow.id
        )

        let result = HouseholdActivityDetector.activities(
            before: .init(profiles: [me, alexBefore], completionIDs: [], rank: 1),
            members: [me, alexNow], leaderboard: [me, alexNow],
            completions: [completion], currentUser: me, now: now
        )

        XCTAssertEqual(events(result).sorted(), [
            "Alex did Vacuum +30", "Alex level 1", "Alex unlocked 4 achievements",
        ].sorted())

        let achievementActivity = result.first {
            if case .achievementsUnlocked = $0.event { return true }
            return false
        }
        XCTAssertEqual(achievementActivity?.displayTitle, "Alex unlocked 4 achievements")
        XCTAssertEqual(achievementActivity?.notificationTitle, "Alex unlocked 4 achievements!")
        XCTAssertEqual(achievementActivity?.notificationBody, "Unlocked 4 new achievements")
    }
}
