import XCTest
@testable import ADultingHD

/// Table-driven checks of the reward rules. Every case runs on a fixed UTC
/// calendar and fixed dates; 2024-03-04 is a Monday.
final class RewardEngineTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = TestFixtures.utc
        calendar.firstWeekday = 1
        return calendar
    }()
    private let me = UUID()

    private func date(_ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2024, month: month, day: day, hour: hour))!
    }

    private func task(
        _ frequency: TaskFrequency = .weekly,
        weekdays: [Int] = [],
        room: String? = nil,
        created: Date? = nil,
        lastCompleted: Date? = nil
    ) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: "Task", description: "", room: nil, frequency: frequency,
            estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        task.scheduledWeekdays = weekdays
        task.room = room
        task.createdAt = created ?? date(3, 1)
        task.lastCompleted = lastCompleted
        return task
    }

    private func done(_ task: HouseholdTask, at when: Date, by profileID: UUID? = nil, bonuses: [String: Int]? = nil) -> TaskCompletion {
        var completion = TaskCompletion(
            id: UUID(), taskId: task.id, taskName: task.name, completedAt: when,
            xpEarned: 10, streakBonus: 0, notes: nil, profileId: profileID ?? me
        )
        completion.periodBonuses = bonuses
        return completion
    }

    // MARK: Timing, Early Bird, and repeat completions

    func testTiming() {
        let friday = Weekday.friday.rawValue
        let cases: [(String, HouseholdTask, Date, RewardEngine.Timing)] = [
            ("overdue", task(.weekly, weekdays: [Weekday.monday.rawValue], created: date(2, 1)), date(3, 6), .due),
            ("due today", task(.weekly, weekdays: [Weekday.wednesday.rawValue]), date(3, 6), .due),
            ("before its day, first time", task(.weekly, weekdays: [friday], created: date(3, 2)), date(3, 6), .early),
            ("before its day, done last week", task(.weekly, weekdays: [friday], lastCompleted: date(3, 1)), date(3, 6), .early),
            ("done this cycle already", task(.weekly, weekdays: [friday], lastCompleted: date(3, 5)), date(3, 6), .repeated),
            ("missed last week's", task(.weekly, weekdays: [friday], lastCompleted: date(2, 23)), date(3, 6), .due),
            ("interval task done this cycle", task(.weekly, lastCompleted: date(3, 4)), date(3, 6), .repeated),
            ("yearly, done last month", task(.yearly, lastCompleted: date(2, 1)), date(3, 6), .repeated),
            ("no schedule, first time", task(.unscheduled), date(3, 6), .due),
            ("no schedule, already done", task(.unscheduled, lastCompleted: date(3, 5)), date(3, 6), .repeated),
        ]
        for (name, task, now, expected) in cases {
            XCTAssertEqual(RewardEngine.timing(of: task, at: now, calendar: calendar), expected, name)
        }
    }

    func testEarlyBirdOnlyForAScheduledTaskBeforeItsDay() {
        let profile = UserProfile()
        func earlyBird(_ timing: RewardEngine.Timing) -> Bool {
            RewardEngine.newAchievements(
                profile: profile, ownCompletions: [], completedTask: task(), timing: timing,
                tasks: [], now: date(3, 6), calendar: calendar
            ).contains("early_bird")
        }
        XCTAssertTrue(earlyBird(.early))
        XCTAssertFalse(earlyBird(.due))
        XCTAssertFalse(earlyBird(.repeated))
    }

    func testRepeatingANotDueYearlyTaskPaysLittle() {
        let yearly = task(.yearly, lastCompleted: date(2, 1))
        XCTAssertGreaterThan(yearly.xpReward, 200)
        let paid = RewardEngine.completionXP(for: yearly, timing: .repeated, streak: 10)
        XCTAssertEqual(paid.xp, RewardEngine.repeatCompletionXP)
        XCTAssertEqual(paid.streakBonus, 0)
        let bonuses = RewardEngine.periodBonuses(
            timing: .repeated, completedTaskWasScheduled: true, tasks: [yearly],
            householdCompletions: [done(yearly, at: date(3, 6))], ownCompletions: [],
            now: date(3, 6), calendar: calendar
        )
        XCTAssertTrue(bonuses.isEmpty)
    }

    // MARK: Consistency bonuses

    func testWeeklyBonusIsEarnableWhenASemiannualTaskIsNotDue() {
        let now = date(3, 6)
        var weekly = task(.weekly, weekdays: [Weekday.monday.rawValue])
        weekly.lastCompleted = date(3, 4)
        let semiannual = task(.semiannually, created: date(1, 1), lastCompleted: date(1, 15))
        let week = calendar.weekInterval(containing: now)!
        XCTAssertTrue(RewardEngine.isConsistent(
            in: week, tasks: [weekly, semiannual], completions: [done(weekly, at: date(3, 4))], calendar: calendar
        ))
    }

    func testWeeklyBonusNeedsEveryTaskDueByWeekEnd() {
        let now = date(3, 6)
        var monday = task(.weekly, weekdays: [Weekday.monday.rawValue])
        monday.lastCompleted = date(3, 4)
        let friday = task(.weekly, weekdays: [Weekday.friday.rawValue], created: date(3, 3))
        let week = calendar.weekInterval(containing: now)!
        XCTAssertFalse(RewardEngine.isConsistent(
            in: week, tasks: [monday, friday], completions: [done(monday, at: date(3, 4))], calendar: calendar
        ))
    }

    func testHousemateCompletionCountsForTheHouseholdTask() {
        let now = date(3, 6)
        var chore = task(.weekly, weekdays: [Weekday.monday.rawValue])
        chore.lastCompleted = date(3, 4)
        let week = calendar.weekInterval(containing: now)!
        XCTAssertTrue(RewardEngine.isConsistent(
            in: week, tasks: [chore], completions: [done(chore, at: date(3, 4), by: UUID())], calendar: calendar
        ))
    }

    func testAPeriodBonusIsPaidOnceEvenFromAnotherDevice() {
        let now = date(3, 6)
        var chore = task(.daily)
        chore.lastCompleted = now
        // This user's completion synced from another device already carries
        // this week's bonus.
        let earlier = done(chore, at: date(3, 5), bonuses: ["weekly": 75])
        let bonuses = RewardEngine.periodBonuses(
            timing: .due, completedTaskWasScheduled: true, tasks: [chore],
            householdCompletions: [earlier, done(chore, at: now)], ownCompletions: [earlier],
            now: now, calendar: calendar
        )
        XCTAssertNil(bonuses["weekly"])
        XCTAssertEqual(bonuses["daily"], RewardEngine.dailyClearBonusXP)
    }

    // MARK: Achievements

    func testRoomSweepWithFreeformRooms() {
        let now = date(3, 6)
        var sink = task(.daily, room: "Mudroom")
        var floor = task(.daily, room: "mudroom ")
        sink.lastCompleted = now
        floor.lastCompleted = now
        let own = [done(sink, at: now), done(floor, at: date(3, 6, hour: 9))]
        func sweep(tasks: [HouseholdTask], own: [TaskCompletion]) -> Bool {
            RewardEngine.newAchievements(
                profile: UserProfile(), ownCompletions: own, completedTask: sink, timing: .due,
                tasks: tasks, now: now, calendar: calendar
            ).contains("room_sweep")
        }
        XCTAssertTrue(sweep(tasks: [sink, floor], own: own))
        let stillDue = task(.daily, room: "Mudroom", created: date(3, 1))
        XCTAssertFalse(sweep(tasks: [sink, floor, stillDue], own: own))
        XCTAssertFalse(sweep(tasks: [sink, floor], own: [own[0]]), "one task isn't a sweep")
    }

    func testEveryAchievementCanBeEarnedAndTheCountIsData() {
        let unobtainable: Set<String> = ["all_kitchen", "all_bathroom"]
        XCTAssertTrue(Set(allAchievements.map(\.id)).isDisjoint(with: unobtainable))
        XCTAssertEqual(ProFeature.achievements.title, "All \(allAchievements.count) Achievements")
    }

    // MARK: Free tier and upgrading

    func testFreeTierUnlocksOnlyFreeAchievements() {
        var chore = task(.daily)
        chore.difficulty = .hard
        var profile = UserProfile()
        profile.id = me
        profile.totalXP = 9_999
        profile.totalTasksCompleted = 99
        let earlier = (1...6).map { done(chore, at: date(3, $0)) }

        func unlocked(_ allowed: Set<String>?) -> [String] {
            RewardEngine.complete(
                chore, notes: nil, profile: profile, householdID: UUID(),
                tasks: [chore], householdCompletions: earlier, ownCompletions: earlier,
                now: date(3, 7), calendar: calendar, allowedAchievementIDs: allowed
            ).profile.unlockedAchievements
        }
        XCTAssertEqual(unlocked(StoreManager.freeAchievementIDs), ["first_task", "ten_tasks", "streak_3"])
        XCTAssertTrue(Set(unlocked(nil)).isSuperset(of: ["fifty_tasks", "streak_7", "level_5", "xp_10000"]))
    }

    func testRetroactiveAchievementsUseTheBestStreakAndSkipUnlockedOnes() {
        var profile = UserProfile()
        profile.totalTasksCompleted = 60
        profile.totalXP = 1_500
        profile.currentStreak = 1
        profile.longestStreak = 14
        profile.unlockedAchievements = ["first_task", "ten_tasks", "streak_3"]

        let earned = RewardEngine.retroactiveAchievements(profile: profile)
        XCTAssertEqual(earned, ["fifty_tasks", "streak_7", "streak_14", "level_5", "xp_1000"])

        profile.unlockedAchievements += earned
        XCTAssertEqual(RewardEngine.retroactiveAchievements(profile: profile), [])
    }

    // MARK: One whole completion

    func testCompletingATaskUpdatesTheTaskProfileAndRecord() {
        var dishes = task(.daily)
        dishes.scheduledOverrideDate = date(3, 5)
        var profile = UserProfile()
        profile.id = me
        let household = UUID()
        let now = date(3, 5)

        let result = RewardEngine.complete(
            dishes, notes: "quick", profile: profile, householdID: household,
            tasks: [dishes], householdCompletions: [], ownCompletions: [],
            now: now, calendar: calendar
        )

        XCTAssertEqual(result.task.lastCompleted, now)
        XCTAssertNil(result.task.scheduledOverrideDate, "Completing clears a reschedule")
        XCTAssertEqual(result.record.oneTimeDueDate, date(3, 5), "…and remembers it for undo")
        XCTAssertEqual(result.record.householdId, household)
        XCTAssertEqual(result.record.profileId, me)
        XCTAssertEqual(result.record.notes, "quick")
        XCTAssertEqual(result.profile.totalXP, result.record.totalXP + result.record.periodBonusTotal)
        XCTAssertEqual(result.profile.coins, result.record.totalXP, "Consistency bonuses add XP, not coins")
        XCTAssertEqual(result.profile.totalTasksCompleted, 1)
        XCTAssertEqual(result.profile.currentStreak, 1)
        XCTAssertTrue(result.newAchievements.contains("first_task"))
        XCTAssertEqual(result.profile.unlockedAchievements, result.newAchievements)
    }
}
