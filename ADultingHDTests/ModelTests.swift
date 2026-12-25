import XCTest
@testable import ADultingHD

final class ModelTests: XCTestCase {

    // MARK: - HouseholdTask

    func testXPRewardCalculation() {
        let easyDaily = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 5, difficulty: .easy, supplies: [], isActive: true
        )
        // easy=1*10=10, daily=max(1,1/7)=1*5=5, time=5/10=0*2=0 → 15
        XCTAssertEqual(easyDaily.xpReward, 15)

        let hardWeekly = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Bathroom",
            frequency: .weekly, estimatedMinutes: 30, difficulty: .hard, supplies: [], isActive: true
        )
        // hard=3*10=30, weekly=max(1,7/7)=1*5=5, time=30/10=3*2=6 → 41
        XCTAssertEqual(hardWeekly.xpReward, 41)

        let epicMonthly = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: nil,
            frequency: .monthly, estimatedMinutes: 60, difficulty: .epic, supplies: [], isActive: true
        )
        // epic=4*10=40, monthly=max(1,30/7)=4*5=20, time=60/10=6*2=12 → 72
        XCTAssertEqual(epicMonthly.xpReward, 72)
    }

    func testScheduledFrequenciesHaveConcreteDefaults() {
        XCTAssertEqual(TaskFrequency.weekly.defaultWeekdays, [2])
        XCTAssertEqual(TaskFrequency.biweekly.defaultWeekdays, [2])
        XCTAssertEqual(TaskFrequency.twiceWeekly.defaultWeekdays, [2, 5])
        XCTAssertTrue(TaskFrequency.daily.defaultWeekdays.isEmpty)
    }

    func testCatalogWeeklyTaskIsAnchoredToItsDefaultDay() {
        let catalogTask = CatalogTask(
            name: "Clean the oven", description: "", suggestedRoom: "Kitchen",
            suggestedFrequency: .weekly, estimatedMinutes: 20,
            difficulty: .medium, supplies: []
        )

        XCTAssertEqual(catalogTask.toHouseholdTask().scheduledWeekdays, [2])
    }

    // MARK: - Assignee Filter

    func testAssigneeFilterAllAlwaysMatches() {
        let me = UUID()
        var task = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        XCTAssertTrue(task.matches(.all, currentProfileId: me))
        task.defaultAssigneeId = UUID()
        XCTAssertTrue(task.matches(.all, currentProfileId: me))
    }

    func testAssigneeFilterMineMatchesOnlyOwnAssignment() {
        let me = UUID()
        var task = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        XCTAssertFalse(task.matches(.mine, currentProfileId: me), "unassigned task should not match Mine")

        task.defaultAssigneeId = UUID()
        XCTAssertFalse(task.matches(.mine, currentProfileId: me), "task assigned to someone else should not match Mine")

        task.defaultAssigneeId = me
        XCTAssertTrue(task.matches(.mine, currentProfileId: me))
    }

    func testAssigneeFilterUnassignedMatchesOnlyNilAssignment() {
        let me = UUID()
        var task = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        XCTAssertTrue(task.matches(.unassigned, currentProfileId: me))

        task.defaultAssigneeId = me
        XCTAssertFalse(task.matches(.unassigned, currentProfileId: me))

        task.defaultAssigneeId = UUID()
        XCTAssertFalse(task.matches(.unassigned, currentProfileId: me))
    }

    func testNamedMemberFilterMatchesAssignmentAndPersonalOwnership() {
        let me = UUID()
        let other = UUID()
        var task = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        XCTAssertFalse(task.matches(.member(other), currentProfileId: me))
        task.defaultAssigneeId = other
        XCTAssertTrue(task.matches(.member(other), currentProfileId: me))
        XCTAssertFalse(task.matches(.member(me), currentProfileId: me))
        task.defaultAssigneeId = me
        XCTAssertTrue(task.matches(.member(me), currentProfileId: me))
        XCTAssertFalse(task.matches(.member(other), currentProfileId: me))
        task.isPersonal = true
        task.defaultAssigneeId = nil
        XCTAssertTrue(task.matches(.member(me), currentProfileId: me))
        XCTAssertFalse(task.matches(.member(other), currentProfileId: me))
    }

    func testPersonalTaskIsMineAndNeverUnassigned() {
        let me = UUID()
        var task = HouseholdTask(
            id: UUID(), name: "Take a shower", description: "", room: "Bathroom",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        task.isPersonal = true
        task.defaultAssigneeId = UUID()

        XCTAssertTrue(task.matches(.mine, currentProfileId: me))
        XCTAssertFalse(task.matches(.unassigned, currentProfileId: me))
    }

    func testLegacyTaskJSONDefaultsNewFields() throws {
        let data = Data("""
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "name": "Clip fingernails",
          "description": "",
          "category": "General",
          "frequency": "Weekly",
          "estimatedMinutes": 10,
          "difficulty": 1,
          "supplies": [],
          "isActive": true
        }
        """.utf8)

        let task = try JSONDecoder().decode(HouseholdTask.self, from: data)

        XCTAssertNil(task.room)
        XCTAssertEqual(task.frequency, .weekly)
        XCTAssertFalse(task.isPersonal)
        XCTAssertTrue(task.scheduledWeekdays.isEmpty)
        XCTAssertTrue(task.checklist.isEmpty)
    }

    func testUnknownLegacyCategoryMigratesToCustomRoom() throws {
        let data = Data("""
        {
          "id": "00000000-0000-0000-0000-000000000002",
          "name": "Clear the mudroom",
          "description": "",
          "category": "Mudroom",
          "frequency": "Monthly",
          "estimatedMinutes": 10,
          "difficulty": 1,
          "supplies": [],
          "isActive": true
        }
        """.utf8)

        let task = try JSONDecoder().decode(HouseholdTask.self, from: data)

        XCTAssertEqual(task.room, "Mudroom")
        XCTAssertEqual(task.category, .general, "custom rooms use the legacy General fallback")
    }

    func testFreeformRoomAndUnscheduledStateRoundTripWithLegacyFallbacks() throws {
        var task = HouseholdTask(
            id: UUID(), name: "Sort the costume closet", description: "",
            room: nil, frequency: .unscheduled, estimatedMinutes: 15,
            difficulty: .medium, supplies: [], isActive: true
        )
        task.room = "Costume Closet"

        let data = try JSONEncoder().encode(task)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let decoded = try JSONDecoder().decode(HouseholdTask.self, from: data)

        XCTAssertEqual(json["room"] as? String, "Costume Closet")
        XCTAssertEqual(json["category"] as? String, "General")
        XCTAssertEqual(json["scheduleFrequency"] as? String, "No Schedule")
        XCTAssertEqual(json["frequency"] as? String, "Weekly")
        XCTAssertEqual(decoded.room, "Costume Closet")
        XCTAssertEqual(decoded.frequency, .unscheduled)
    }

    func testLegacyRoomStylingUsesTheSameNormalizedIdentityAsGrouping() {
        XCTAssertEqual(TaskCategory.legacyFallback(for: "kitchen"), .kitchen)
        XCTAssertEqual(TaskCategory.legacyFallback(for: "LIVING ROOM"), .livingRoom)
        XCTAssertEqual(HouseholdTask.roomIdentity("Café"), HouseholdTask.roomIdentity("cafe"))
    }

    func testExplicitGeneralRoomIsDistinctFromLegacyGeneralCategory() throws {
        var task = try JSONDecoder().decode(HouseholdTask.self, from: Data("""
        {
          "id": "00000000-0000-0000-0000-000000000003",
          "name": "Legacy task",
          "description": "",
          "category": "General",
          "frequency": "Weekly",
          "estimatedMinutes": 10,
          "difficulty": 1,
          "supplies": [],
          "isActive": true
        }
        """.utf8))
        XCTAssertNil(task.room)

        task.room = "General"
        let roundTripped = try JSONDecoder().decode(
            HouseholdTask.self,
            from: JSONEncoder().encode(task)
        )
        XCTAssertEqual(roundTripped.room, "General")
    }

    // MARK: - UserProfile

    func testLevelCalculation() {
        var profile = UserProfile()
        XCTAssertEqual(profile.level, 0)

        profile.totalXP = 100
        XCTAssertEqual(profile.level, 1)

        profile.totalXP = 300  // 100 + 200 = 300 needed for level 2
        XCTAssertEqual(profile.level, 2)

        profile.totalXP = 600  // 100 + 200 + 300 = 600 for level 3
        XCTAssertEqual(profile.level, 3)
    }

    func testXPProgress() {
        var profile = UserProfile()
        profile.totalXP = 50
        // Level 0, need 100 for level 1
        XCTAssertEqual(profile.level, 0)
        XCTAssertEqual(profile.xpProgress, 0.5, accuracy: 0.01)
    }

    func testStreakBonusXPScalesWithStreakAndCaps() {
        XCTAssertEqual(UserProfile.streakBonusXP(for: 0), 0)
        XCTAssertEqual(UserProfile.streakBonusXP(for: 1), 2)
        XCTAssertEqual(UserProfile.streakBonusXP(for: 7), 14)
        XCTAssertEqual(UserProfile.streakBonusXP(for: 25), 50)
        XCTAssertEqual(UserProfile.streakBonusXP(for: 100), 50)
    }

    func testLevelTitles() {
        var profile = UserProfile()
        XCTAssertEqual(profile.levelTitle, "Rookie Roommate")

        profile.totalXP = 100
        XCTAssertEqual(profile.levelTitle, "Tidy Trainee")

        profile.totalXP = 2100 // level 5+
        XCTAssert(profile.level >= 5)
    }

    func testLevelClosedFormMatchesExactBoundariesAndExtremeInputs() {
        var profile = UserProfile()
        for expectedLevel in 0...25 {
            let threshold = expectedLevel * (expectedLevel + 1) / 2 * 100
            let nextThreshold = (expectedLevel + 1) * (expectedLevel + 2) / 2 * 100
            if threshold > 0 {
                profile.totalXP = threshold - 1
                XCTAssertEqual(profile.level, expectedLevel - 1)
                XCTAssertGreaterThan(profile.xpProgress, 0.9)
                XCTAssertLessThan(profile.xpProgress, 1.0)
            }
            profile.totalXP = threshold
            XCTAssertEqual(profile.level, expectedLevel)
            XCTAssertEqual(profile.xpForCurrentLevel, threshold)
            XCTAssertEqual(profile.xpForNextLevel, nextThreshold)
            XCTAssertEqual(profile.xpProgress, 0, accuracy: 0.0001)
        }

        for negativeXP in [Int.min, -1000, -1] {
            profile.totalXP = negativeXP
            XCTAssertEqual(profile.level, 0)
            XCTAssertEqual(profile.xpForCurrentLevel, 0)
            XCTAssertEqual(profile.xpForNextLevel, 100)
            XCTAssertEqual(profile.xpProgress, 0, accuracy: 0.0001)
        }

        var capped = UserProfile()
        capped.totalXP = UserProfile.maxTotalXP
        XCTAssertEqual(capped.level, UserProfile.maxLevel)
        XCTAssertEqual(capped.xpForCurrentLevel, UserProfile.maxTotalXP)
        XCTAssertEqual(capped.xpForNextLevel, UserProfile.maxTotalXP)
        XCTAssertEqual(capped.xpProgress, 1.0, accuracy: 0.0001)

        profile.totalXP = Int.max
        XCTAssertEqual(profile.level, UserProfile.maxLevel)
        XCTAssertEqual(profile.xpForCurrentLevel, UserProfile.maxTotalXP)
        XCTAssertEqual(profile.xpForNextLevel, UserProfile.maxTotalXP)
        XCTAssertEqual(profile.xpProgress, 1.0, accuracy: 0.0001)

        XCTAssertEqual(UserProfile.streakBonusXP(for: Int.max), 50)
        XCTAssertEqual(UserProfile.streakBonusXP(for: Int.min), 0)
    }

    func testOverflowSafeCompletionAndTaskSums() {
        let maxCompletion = TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Max", completedAt: Date(),
            xpEarned: Int.max, streakBonus: Int.max, notes: nil,
            periodBonuses: ["daily": Int.max, "weekly": Int.max]
        )
        XCTAssertEqual(maxCompletion.totalXP, TaskCompletion.maxXPEarned + TaskCompletion.maxStreakBonus)
        XCTAssertEqual(maxCompletion.periodBonusTotal, TaskCompletion.maxPeriodBonus * 2)

        let minCompletion = TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Min", completedAt: Date(),
            xpEarned: Int.min, streakBonus: -1, notes: nil,
            periodBonuses: ["daily": Int.min, "weekly": -1]
        )
        XCTAssertEqual(minCompletion.totalXP, 0)
        XCTAssertEqual(minCompletion.periodBonusTotal, 0)

        let hugeTasks = [
            HouseholdTask(
                id: UUID(), name: "A", description: "", room: "Kitchen",
                frequency: .daily, estimatedMinutes: Int.max, difficulty: .epic, supplies: [], isActive: true
            ),
            HouseholdTask(
                id: UUID(), name: "B", description: "", room: "Kitchen",
                frequency: .yearly, estimatedMinutes: Int.max, difficulty: .epic, supplies: [], isActive: true
            ),
        ]
        XCTAssertEqual(hugeTasks.totalMinutes, HouseholdTask.maxEstimatedMinutes * 2)
        XCTAssertGreaterThan(hugeTasks.totalXP, 0)

        let negativeTasks = [
            HouseholdTask(
                id: UUID(), name: "C", description: "", room: "Kitchen",
                frequency: .daily, estimatedMinutes: Int.min, difficulty: .easy, supplies: [], isActive: true
            ),
            HouseholdTask(
                id: UUID(), name: "D", description: "", room: "Kitchen",
                frequency: .daily, estimatedMinutes: -10, difficulty: .easy, supplies: [], isActive: true
            ),
        ]
        XCTAssertEqual(negativeTasks.totalMinutes, 0)
        XCTAssertEqual(negativeTasks.totalXP, 30)

        // Order independence when mixing huge positive and negative inputs
        let mixedA = [
            HouseholdTask(id: UUID(), name: "Max", description: "", room: "Kitchen",
                          frequency: .daily, estimatedMinutes: Int.max, difficulty: .easy, supplies: [], isActive: true),
            HouseholdTask(id: UUID(), name: "One", description: "", room: "Kitchen",
                          frequency: .daily, estimatedMinutes: 1, difficulty: .easy, supplies: [], isActive: true),
            HouseholdTask(id: UUID(), name: "Neg", description: "", room: "Kitchen",
                          frequency: .daily, estimatedMinutes: -1, difficulty: .easy, supplies: [], isActive: true),
        ]
        let mixedB = [mixedA[0], mixedA[2], mixedA[1]]
        XCTAssertEqual(mixedA.totalMinutes, HouseholdTask.maxEstimatedMinutes + 1)
        XCTAssertEqual(mixedA.totalMinutes, mixedB.totalMinutes)
    }

    func testMultiRecordLeaderboardAndStatsAggregatesDoNotOverflow() {
        let now = Date()
        let calendar = Calendar.current
        let alice = UserProfile(name: "Alice")
        let task = HouseholdTask(
            id: UUID(), name: "Clean", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        let maxRecord = TaskCompletion(
            id: UUID(), taskId: task.id, taskName: task.name, completedAt: now,
            xpEarned: Int.max, streakBonus: Int.max, notes: nil, profileId: alice.id
        )
        let plusOne = TaskCompletion(
            id: UUID(), taskId: task.id, taskName: task.name, completedAt: now,
            xpEarned: 1, streakBonus: 0, notes: nil, profileId: alice.id
        )
        let negative = TaskCompletion(
            id: UUID(), taskId: task.id, taskName: task.name, completedAt: now,
            xpEarned: -1, streakBonus: Int.min, notes: nil, profileId: alice.id
        )

        let orderA = [maxRecord, plusOne, negative]
        let orderB = [maxRecord, negative, plusOne]

        let entriesA = WeeklyLeaderboard.entries(
            members: [alice], completions: orderA, referenceDate: now, calendar: calendar
        )
        let entriesB = WeeklyLeaderboard.entries(
            members: [alice], completions: orderB, referenceDate: now, calendar: calendar
        )
        let expectedClampedXP = TaskCompletion.maxXPEarned + TaskCompletion.maxStreakBonus + 1
        XCTAssertEqual(entriesA.first?.weeklyXP, expectedClampedXP)
        XCTAssertEqual(entriesA.first?.weeklyXP, entriesB.first?.weeklyXP)
        XCTAssertEqual(entriesA.first?.taskCount, 3)

        let statsA = StatsAggregates(
            householdCompletions: orderA, tasks: [task],
            profileID: alice.id, now: now, calendar: calendar
        )
        let statsB = StatsAggregates(
            householdCompletions: orderB, tasks: [task],
            profileID: alice.id, now: now, calendar: calendar
        )
        let today = calendar.startOfDay(for: now)
        XCTAssertEqual(statsA.completionCount, 3)
        XCTAssertEqual(statsA.days[today]?.xp, expectedClampedXP)
        XCTAssertEqual(statsA.days[today]?.xp, statsB.days[today]?.xp)
        XCTAssertEqual(statsA.days[today]?.count, 3)
    }

    // MARK: - TaskFrequency

    func testFrequencyDays() {
        XCTAssertEqual(TaskFrequency.unscheduled.days, 0)
        XCTAssertEqual(TaskFrequency.daily.days, 1)
        XCTAssertEqual(TaskFrequency.weekly.days, 7)
        XCTAssertEqual(TaskFrequency.biweekly.days, 14)
        XCTAssertEqual(TaskFrequency.monthly.days, 30)
        XCTAssertEqual(TaskFrequency.quarterly.days, 90)
        XCTAssertEqual(TaskFrequency.yearly.days, 365)
    }

    // MARK: - Task Catalog

    func testCatalogTasksHaveUniqueNames() {
        let names = taskCatalog.map(\.name)
        XCTAssertEqual(names.count, Set(names).count, "Catalog tasks should have unique names")
    }

    func testCatalogTasksHaveValidXPRewards() {
        for task in taskCatalog {
            XCTAssertGreaterThan(task.toHouseholdTask().xpReward, 0, "\(task.name) should have positive XP")
        }
    }

    func testEveryHomeLocationHasScopedCatalogSuggestions() {
        XCTAssertEqual(
            Set(HomeLocation.allCases.map(\.id)).count,
            HomeLocation.allCases.count,
            "Home locations should have stable unique identifiers"
        )

        for location in HomeLocation.allCases {
            let recommendations = onboardingRecommendedCatalogTasks(for: [location])
            XCTAssertFalse(
                recommendations.isEmpty,
                "\(location.rawValue) should offer at least one catalog suggestion"
            )
            XCTAssertTrue(
                recommendations.contains { task in
                    task.suggestedRoom != nil && location.matches(taskRoom: task.suggestedRoom)
                }
            )
        }
    }

    func testPrimaryHomeLocationsAreDistinct() {
        XCTAssertEqual(Set(HomeLocation.primaryCases).count, 9)
    }

    func testOnboardingRecommendationsAreFocusedAndScopedToSelectedRooms() {
        let requested: Set<HomeLocation> = [.kitchen, .bathroom]
        let recommendations = onboardingRecommendedCatalogTasks(for: requested)

        XCTAssertFalse(recommendations.isEmpty)
        XCTAssertEqual(recommendations.count, Set(recommendations.map(\.name)).count)
        for location in requested {
            let inRoom = recommendations.filter { task in task.suggestedRoom.map { location.matches(taskRoom: $0) } ?? false }
            XCTAssertFalse(inRoom.isEmpty)
            XCTAssertLessThanOrEqual(inRoom.count, 3)
        }
        XCTAssertEqual(recommendations.first?.name, "Wash dishes")
    }

    func testOnboardingCustomTaskRequiresOnlyAName() throws {
        let task = try XCTUnwrap(makeOnboardingCustomTask(named: "  Polish the moon  "))

        XCTAssertEqual(task.name, "Polish the moon")
        XCTAssertNil(task.room)
        XCTAssertEqual(task.frequency, .unscheduled)
        XCTAssertNil(task.nextOccurrence())
        XCTAssertNil(makeOnboardingCustomTask(named: "   "))
    }

    func testCatalogTemplateCopiesEditableDefaults() {
        let template = taskCatalog[0]
        var task = template.toHouseholdTask()

        XCTAssertEqual(task.room, template.suggestedRoom)
        XCTAssertEqual(task.frequency, template.suggestedFrequency)

        task.room = nil
        task.frequency = .unscheduled
        task.supplies = []
        task.difficulty = .epic

        XCTAssertNil(task.room)
        XCTAssertEqual(task.frequency, .unscheduled)
        XCTAssertFalse(template.supplies.isEmpty)
        XCTAssertNotEqual(template.difficulty, task.difficulty)
    }

    func testStarterAvatarsAreFreeAndHaveImages() {
        let starterIDs = ["raccoon", "turtle", "otter", "capybara"]
        let starters = starterIDs.compactMap(avatarItem(byId:))

        XCTAssertEqual(starters.count, starterIDs.count)
        XCTAssertTrue(starters.allSatisfy { $0.cost == 0 && $0.imageName != nil })
    }

    // MARK: - Difficulty

    func testDifficultyComparable() {
        XCTAssertTrue(Difficulty.easy < Difficulty.medium)
        XCTAssertTrue(Difficulty.medium < Difficulty.hard)
        XCTAssertTrue(Difficulty.hard < Difficulty.epic)
    }

    // MARK: - Achievements

    func testAllAchievementsHaveUniqueIDs() {
        let ids = allAchievements.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "Achievements should have unique IDs")
    }

    // MARK: - WeeklyLeaderboard

    private func makeCompletion(profileId: UUID?, xp: Int, streakBonus: Int = 0, daysAgo: Int = 0) -> TaskCompletion {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!
        return TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Test", completedAt: date,
            xpEarned: xp, streakBonus: streakBonus, notes: nil, profileId: profileId
        )
    }

    func testWeeklyLeaderboardSumsXPAndStreakBonusPerMember() {
        var alice = UserProfile(); alice.name = "Alice"
        var bob = UserProfile(); bob.name = "Bob"
        let completions = [
            makeCompletion(profileId: alice.id, xp: 10, streakBonus: 5),
            makeCompletion(profileId: alice.id, xp: 20),
            makeCompletion(profileId: bob.id, xp: 15),
        ]
        let entries = WeeklyLeaderboard.entries(members: [alice, bob], completions: completions)
        XCTAssertEqual(entries.first?.profile.name, "Alice")
        XCTAssertEqual(entries.first?.weeklyXP, 35)
        XCTAssertEqual(entries.last?.profile.name, "Bob")
        XCTAssertEqual(entries.last?.weeklyXP, 15)
    }

    func testWeeklyLeaderboardExcludesCompletionsOutsideCurrentWeek() {
        let alice = UserProfile()
        let completions = [
            makeCompletion(profileId: alice.id, xp: 10, daysAgo: 0),
            makeCompletion(profileId: alice.id, xp: 999, daysAgo: 30),
        ]
        let entries = WeeklyLeaderboard.entries(members: [alice], completions: completions)
        XCTAssertEqual(entries.first?.weeklyXP, 10)
    }

    func testWeeklyLeaderboardIgnoresLegacyCompletionsWithNoProfileId() {
        let alice = UserProfile()
        let completions = [makeCompletion(profileId: nil, xp: 50)]
        let entries = WeeklyLeaderboard.entries(members: [alice], completions: completions)
        XCTAssertEqual(entries.first?.weeklyXP, 0)
    }

    func testWeeklyLeaderboardMembersWithNoCompletionsScoreZero() {
        let alice = UserProfile()
        let bob = UserProfile()
        let entries = WeeklyLeaderboard.entries(members: [alice, bob], completions: [])
        XCTAssertEqual(entries.map(\.weeklyXP), [0, 0])
    }

    func testSuperstarIsNilForSoloHousehold() {
        let alice = UserProfile()
        let entries = WeeklyLeaderboard.entries(members: [alice], completions: [makeCompletion(profileId: alice.id, xp: 100)])
        XCTAssertNil(WeeklyLeaderboard.superstar(among: entries))
    }

    func testSuperstarIsNilWhenNoOneHasEarnedXP() {
        let entries = WeeklyLeaderboard.entries(members: [UserProfile(), UserProfile()], completions: [])
        XCTAssertNil(WeeklyLeaderboard.superstar(among: entries))
    }

    func testSuperstarIsNilOnATie() {
        let alice = UserProfile()
        let bob = UserProfile()
        let completions = [
            makeCompletion(profileId: alice.id, xp: 20),
            makeCompletion(profileId: bob.id, xp: 20),
        ]
        let entries = WeeklyLeaderboard.entries(members: [alice, bob], completions: completions)
        XCTAssertNil(WeeklyLeaderboard.superstar(among: entries))
    }

    func testSuperstarIsTheTopScorer() {
        var alice = UserProfile(); alice.name = "Alice"
        let bob = UserProfile()
        let completions = [
            makeCompletion(profileId: alice.id, xp: 50),
            makeCompletion(profileId: bob.id, xp: 20),
        ]
        let entries = WeeklyLeaderboard.entries(members: [alice, bob], completions: completions)
        XCTAssertEqual(WeeklyLeaderboard.superstar(among: entries)?.profile.name, "Alice")
    }
    func testContributionSortingAndTiedRanks() {
        let alice = UserProfile()
        let bob = UserProfile()
        let records = [
            makeCompletion(profileId: alice.id, xp: 10),
            makeCompletion(profileId: alice.id, xp: 10),
            makeCompletion(profileId: bob.id, xp: 100)
        ]
        let byTasks = WeeklyLeaderboard.entries(members: [alice, bob], completions: records, metric: .tasks)
        let byXP = WeeklyLeaderboard.entries(members: [alice, bob], completions: records, metric: .xp)
        XCTAssertEqual(byTasks.first?.id, alice.id)
        XCTAssertEqual(byTasks.first?.taskCount, 2)
        XCTAssertEqual(byXP.first?.id, bob.id)
        let tied = WeeklyLeaderboard.entries(members: [alice, bob], completions: [])
        XCTAssertEqual(tied.map { WeeklyLeaderboard.rank(of: $0, among: tied, metric: .tasks) }, [1, 1])
    }

    func testContributionHistoryDeduplicatesAndExcludesFutureRecords() {
        let member = UserProfile()
        let old = makeCompletion(profileId: member.id, xp: 30, daysAgo: 30)
        let future = makeCompletion(profileId: member.id, xp: 999, daysAgo: -1)
        let entries = WeeklyLeaderboard.entries(
            members: [member], completions: [old, old, future], period: .allTime
        )
        XCTAssertEqual(entries.first?.taskCount, 1)
        XCTAssertEqual(entries.first?.weeklyXP, 30)
    }

    func testWeeklyCrownUsesCompletedWeekAndSharesTies() {
        var calendar = TestFixtures.utc
        calendar.firstWeekday = 2
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 11))!
        let start = calendar.weekInterval(containing: now)!.start
        let alice = UserProfile()
        let bob = UserProfile()
        func record(_ member: UserProfile, _ date: Date, _ xp: Int) -> TaskCompletion {
            TaskCompletion(id: UUID(), taskId: UUID(), taskName: "Chore",
                           completedAt: date, xpEarned: xp, streakBonus: 0,
                           notes: nil, profileId: member.id)
        }
        let records = [
            record(alice, start.addingTimeInterval(-60), 50),
            record(bob, start.addingTimeInterval(-60), 50),
            record(bob, start, 999)
        ]
        let winners = WeeklyLeaderboard.previousWeekChampions(
            members: [alice, bob], completions: records, referenceDate: now, calendar: calendar
        )
        XCTAssertEqual(Set(winners.map(\.id)), Set([alice.id, bob.id]))
        XCTAssertEqual(winners.map(\.weeklyXP), [50, 50])
        XCTAssertTrue(WeeklyLeaderboard.previousWeekChampions(
            members: [alice, bob], completions: records,
            referenceDate: calendar.date(byAdding: .day, value: 14, to: now)!, calendar: calendar
        ).isEmpty)
        XCTAssertTrue(WeeklyLeaderboard.previousWeekChampions(
            members: [alice], completions: records, referenceDate: now, calendar: calendar
        ).isEmpty)
    }

    @MainActor
    func testHouseholdContributionsExcludeOtherHomesAndPrivateTasks() {
        let home = UUID(), other = UUID(), privateTask = UUID()
        let member = UserProfile()
        var shared = makeCompletion(profileId: member.id, xp: 10)
        shared.householdId = home
        var foreign = makeCompletion(profileId: member.id, xp: 100)
        foreign.householdId = other
        let personal = TaskCompletion(
            id: UUID(), taskId: privateTask, taskName: "Private",
            completedAt: Date(), xpEarned: 100, streakBonus: 0, notes: nil,
            profileId: member.id, householdId: home, isPersonal: true
        )
        let legacy = makeCompletion(profileId: member.id, xp: 100)
        let filtered = DataStore.completionsForSharing([shared, foreign, personal, legacy], householdID: home)
        XCTAssertEqual(filtered.map(\.id), [shared.id])
    }

}
