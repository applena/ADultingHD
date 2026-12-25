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

    private func chore(by member: UserProfile, xp: Int, at date: Date? = nil) -> TaskCompletion {
        TestFixtures.completion(taskName: "Dishes", at: date ?? now, xp: xp, profileId: member.id)
    }

    /// Runs detection from `before` (as `known` members) to `after`.
    private func detect(
        me: UserProfile, known: [UserProfile], members: [UserProfile],
        before: [TaskCompletion], after: [TaskCompletion]
    ) -> [HouseholdActivity] {
        HouseholdActivityDetector.activities(
            before: .init(profiles: known, completionIDs: Set(before.map(\.id)), contributions: before),
            members: members, contributions: after, completions: after, currentUser: me, now: now
        )
    }

    private func passes(_ activities: [HouseholdActivity]) -> [String] {
        events(activities).filter { $0.contains("passed you") }
    }

    func testAloneThereIsNothingToReport() {
        let me = member("Me", xp: 10)
        let result = HouseholdActivityDetector.activities(
            before: .init(profiles: [], completionIDs: [], contributions: []),
            members: [me], contributions: [], completions: [], currentUser: me, now: now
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
        let mine = chore(by: me, xp: 100)

        let result = detect(
            me: me, known: [me, alexBefore], members: [me, alexNow, sam],
            before: [mine], after: [mine, chore(by: alexNow, xp: 30)]
        )

        XCTAssertEqual(events(result).sorted(), [
            "Alex did Dishes +30", "Alex level 1", "Alex unlocked First Steps", "Sam joined",
        ].sorted())
    }

    func testKnownMemberStartingAtZeroXPReportsFirstChores() {
        let me = member("Me", xp: 500)
        let alexBefore = member("Alex", xp: 0)
        var alexNow = alexBefore
        alexNow.totalXP = 120
        alexNow.unlockedAchievements = ["first_task"]
        let mine = chore(by: me, xp: 500)

        let result = detect(
            me: me, known: [me, alexBefore], members: [me, alexNow],
            before: [mine], after: [mine, chore(by: alexNow, xp: 120)]
        )

        XCTAssertEqual(events(result).sorted(), [
            "Alex did Dishes +120", "Alex level 1", "Alex unlocked First Steps",
        ])
    }

    func testUnchangedZeroXPMemberReportsNothing() {
        let me = member("Me", xp: 0)
        let alex = member("Alex", xp: 0)

        XCTAssertTrue(detect(me: me, known: [me, alex], members: [me, alex], before: [], after: []).isEmpty)
    }

    func testSomeoneWhoWasBehindPassesYou() {
        let me = member("Me", xp: 200)
        let alex = member("Alex", xp: 150)
        let before = [chore(by: me, xp: 50), chore(by: alex, xp: 20)]

        let result = detect(
            me: me, known: [me, alex], members: [me, alex],
            before: before, after: before + [chore(by: alex, xp: 40)]
        )

        XCTAssertEqual(passes(result), ["Alex passed you, now #2"])
    }

    func testBreakingATiePassesYouButReachingOneDoesNot() {
        let me = member("Me", xp: 50)
        let alex = member("Alex", xp: 50)
        let mine = chore(by: me, xp: 50)
        let tie = [mine, chore(by: alex, xp: 50)]

        XCTAssertEqual(passes(detect(
            me: me, known: [me, alex], members: [me, alex], before: [mine], after: tie
        )), [])
        XCTAssertEqual(passes(detect(
            me: me, known: [me, alex], members: [me, alex],
            before: tie, after: tie + [chore(by: alex, xp: 10)]
        )), ["Alex passed you, now #2"])
    }

    func testAllTimeXPWithoutSharedCompletionDoesNotPassYou() {
        let me = member("Me", xp: 200)
        let alexBefore = member("Alex", xp: 150)
        var alexNow = alexBefore
        alexNow.totalXP = 900
        let mine = [chore(by: me, xp: 50)]

        let result = detect(
            me: me, known: [me, alexBefore], members: [me, alexNow], before: mine, after: mine
        )

        XCTAssertEqual(passes(result), [])
    }

    func testUndoingYourOwnChoreDoesNotCountAsBeingPassed() {
        let me = member("Me", xp: 60)
        let alex = member("Alex", xp: 50)
        let kept = [chore(by: me, xp: 40), chore(by: alex, xp: 50)]

        let result = detect(
            me: me, known: [me, alex], members: [me, alex],
            before: kept + [chore(by: me, xp: 20)], after: kept
        )

        XCTAssertEqual(passes(result), [])
    }

    func testLastWeeksRankingResettingDoesNotPassYou() {
        let me = member("Me", xp: 200)
        let alex = member("Alex", xp: 150)
        let lastWeek = now.addingTimeInterval(-8 * 86_400)
        // You led last week; the new week starts level.
        let before = [chore(by: me, xp: 90, at: lastWeek), chore(by: alex, xp: 40, at: lastWeek)]

        let result = detect(
            me: me, known: [me, alex], members: [me, alex], before: before, after: before
        )

        XCTAssertEqual(passes(result), [])
    }

    func testNewMemberAlreadyAheadDoesNotPassSomeoneWithoutXP() {
        let me = member("Me", xp: 0)
        let alex = member("Alex", xp: 300)

        let result = detect(
            me: me, known: [me], members: [me, alex], before: [], after: [chore(by: alex, xp: 80)]
        )

        XCTAssertEqual(events(result), ["Alex joined"])
    }

    func testNewMemberWhoOvertakesYourXPPassesYou() {
        let me = member("Me", xp: 50)
        let alex = member("Alex", xp: 80)
        let mine = chore(by: me, xp: 50)

        let result = detect(
            me: me, known: [me], members: [me, alex],
            before: [mine], after: [mine, chore(by: alex, xp: 80)]
        )

        XCTAssertEqual(passes(result), ["Alex passed you, now #2"])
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
