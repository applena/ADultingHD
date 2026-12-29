import XCTest
@testable import ADultingHD

/// Coverage for `DataStore` task-mutation methods that don't fit the pure
/// `HouseholdTask`/`Recurrence` model tests (`ModelTests`, `RecurrenceTests`)
/// or the `TaskStore` round-trip tests (`StorageTests`) — specifically
/// `rescheduleTask` (the drag-to-reschedule entry point, issue #25) and its
/// interaction with a real schedule edit made afterward via `updateTask`.
@MainActor
final class DataStoreTests: XCTestCase {

    /// A fixed, UTC-based calendar so weekday math doesn't depend on the
    /// machine running the test — matches `RecurrenceTests`' fixture.
    private let utc = TestFixtures.utc

    private func makeTask(frequency: TaskFrequency = .weekly, scheduledWeekdays: [Int] = [Weekday.monday.rawValue], createdAt: Date = Date()) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: frequency, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
        task.scheduledWeekdays = scheduledWeekdays
        task.createdAt = createdAt
        return task
    }

    func testMergeCloudTasksPreservesLocalRecurrenceMetadata() {
        let createdAt = TestFixtures.date(2024, 3, 4)
        var localTask = makeTask(createdAt: createdAt)
        localTask.scheduledOverrideDate = TestFixtures.date(2024, 3, 6)

        var cloudTask = localTask
        cloudTask.name = "Cloud name"
        cloudTask.createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        cloudTask.scheduledOverrideDate = nil

        let merged = CloudMerge.mergeCloudTasks([cloudTask], preserving: [localTask], completions: [])

        XCTAssertEqual(merged.first?.name, "Cloud name")
        XCTAssertEqual(merged.first?.createdAt, createdAt)
        XCTAssertEqual(merged.first?.scheduledOverrideDate, localTask.scheduledOverrideDate)
    }

    private func completion(of task: HouseholdTask, at date: Date) -> TaskCompletion {
        TaskCompletion(
            id: UUID(), taskId: task.id, taskName: task.name, completedAt: date,
            xpEarned: 10, streakBonus: 0, notes: nil, profileId: nil
        )
    }

    func testMergeClearsRescheduleWhenHousemateCompletedTask() {
        var localTask = makeTask(createdAt: TestFixtures.date(2024, 3, 1))
        localTask.lastCompleted = TestFixtures.date(2024, 3, 2)
        localTask.scheduledOverrideDate = TestFixtures.date(2024, 3, 9)
        var cloudTask = localTask
        cloudTask.scheduledOverrideDate = nil
        cloudTask.lastCompleted = TestFixtures.date(2024, 3, 8)

        let merged = CloudMerge.mergeCloudTasks([cloudTask], preserving: [localTask], completions: [])

        XCTAssertNil(merged.first?.scheduledOverrideDate)
        XCTAssertEqual(merged.first?.lastCompleted, TestFixtures.date(2024, 3, 8))
    }

    func testMergeClearsOneTimeDueDateWhenHousemateCompletedIt() {
        var localTask = makeTask(frequency: .unscheduled, createdAt: TestFixtures.date(2024, 3, 1))
        localTask.scheduledOverrideDate = TestFixtures.date(2024, 3, 5)
        var cloudTask = localTask
        cloudTask.scheduledOverrideDate = nil
        let housemateDone = completion(of: localTask, at: TestFixtures.date(2024, 3, 5))

        let merged = CloudMerge.mergeCloudTasks([cloudTask], preserving: [localTask], completions: [housemateDone])

        XCTAssertNil(merged.first?.scheduledOverrideDate)
        XCTAssertEqual(merged.first?.isDue(on: TestFixtures.date(2024, 3, 6)), false)
    }

    func testMergeKeepsLocalRescheduleWithoutNewerCompletion() {
        var localTask = makeTask(createdAt: TestFixtures.date(2024, 3, 1))
        localTask.lastCompleted = TestFixtures.date(2024, 3, 2)
        localTask.scheduledOverrideDate = TestFixtures.date(2024, 3, 9)
        var cloudTask = localTask
        cloudTask.scheduledOverrideDate = nil

        let merged = CloudMerge.mergeCloudTasks(
            [cloudTask], preserving: [localTask],
            completions: [completion(of: localTask, at: TestFixtures.date(2024, 3, 2))]
        )

        XCTAssertEqual(merged.first?.scheduledOverrideDate, TestFixtures.date(2024, 3, 9))
    }

    func testMergeKeepsNewestKnownCompletionOverStaleCloudRecord() {
        var localTask = makeTask(createdAt: TestFixtures.date(2024, 3, 1))
        localTask.lastCompleted = TestFixtures.date(2024, 3, 10)
        var cloudTask = localTask
        cloudTask.lastCompleted = TestFixtures.date(2024, 3, 4)
        let history = [
            completion(of: localTask, at: TestFixtures.date(2024, 3, 4)),
            completion(of: localTask, at: TestFixtures.date(2024, 3, 10)),
        ]

        let merged = CloudMerge.mergeCloudTasks([cloudTask], preserving: [localTask], completions: history)

        XCTAssertEqual(merged.first?.lastCompleted, TestFixtures.date(2024, 3, 10))
    }

    func testUpdateTaskClearsOverrideWhenRecurrenceRuleChanges() async {
        let dataStore = DataStore.isolated()
        let original = makeTask()
        dataStore.tasks = [original]

        // Simulate a manual drag-to-reschedule (issue #25): the override is
        // set without touching the recurring schedule.
        var rescheduled = original
        rescheduled.scheduledOverrideDate = Date()
        await dataStore.updateTask(rescheduled)
        XCTAssertNotNil(dataStore.tasks.first?.scheduledOverrideDate)

        // A real schedule edit afterward — changing the scheduled weekday —
        // must supersede the stale override, not silently lose to it.
        var edited = dataStore.tasks[0]
        edited.scheduledWeekdays = [Weekday.friday.rawValue]
        await dataStore.updateTask(edited)

        XCTAssertNil(dataStore.tasks.first?.scheduledOverrideDate, "editing the recurring schedule should clear a stale manual override")
        XCTAssertEqual(dataStore.tasks.first?.scheduledWeekdays, [Weekday.friday.rawValue])
    }

    func testUpdateTaskPreservesOverrideWhenRecurrenceRuleUnchanged() async {
        let dataStore = DataStore.isolated()
        let original = makeTask()
        dataStore.tasks = [original]

        var rescheduled = original
        rescheduled.scheduledOverrideDate = Date()
        await dataStore.updateTask(rescheduled)

        // An edit that doesn't touch the recurrence rule (e.g. renaming the
        // task, or `rescheduleTask` itself) should leave the override alone.
        var renamed = dataStore.tasks[0]
        renamed.name = "Renamed"
        await dataStore.updateTask(renamed)

        XCTAssertNotNil(dataStore.tasks.first?.scheduledOverrideDate)
        XCTAssertEqual(dataStore.tasks.first?.name, "Renamed")
    }

    func testUpdateTaskPreservesNewOneTimeDateWhenChangingFromRecurring() async {
        let dataStore = DataStore.isolated()
        let dueDate = TestFixtures.date(2026, 9, 1)
        var original = makeTask(frequency: .weekly)
        original.scheduledOverrideDate = dueDate
        dataStore.tasks = [original]

        var edited = original
        edited.frequency = .unscheduled
        edited.scheduledWeekdays = []
        edited.scheduledOverrideDate = dueDate
        await dataStore.updateTask(edited)

        XCTAssertEqual(dataStore.tasks.first?.frequency, .unscheduled)
        XCTAssertEqual(dataStore.tasks.first?.scheduledOverrideDate, dueDate)
        XCTAssertEqual(dataStore.tasks.first?.nextOccurrence(calendar: utc), utc.startOfDay(for: dueDate))
    }

    // MARK: - rescheduleTask (the drag-to-reschedule entry point)

    func testRescheduleTaskSetsOverrideForDifferentDay() async {
        let dataStore = DataStore.isolated()
        // Created Monday, scheduled for Monday: first occurrence is that Monday.
        let monday = TestFixtures.date(2024, 3, 4)
        let task = makeTask(scheduledWeekdays: [Weekday.monday.rawValue], createdAt: monday)
        dataStore.tasks = [task]

        let wednesday = TestFixtures.date(2024, 3, 6)
        await dataStore.rescheduleTask(task, to: wednesday, on: monday, calendar: utc)

        XCTAssertEqual(dataStore.tasks.first?.scheduledOverrideDate, utc.startOfDay(for: wednesday))
        // The underlying recurring schedule is untouched.
        XCTAssertEqual(dataStore.tasks.first?.scheduledWeekdays, [Weekday.monday.rawValue])
    }

    func testRescheduleTaskOntoCurrentOccurrenceDayIsNoOp() async {
        let dataStore = DataStore.isolated()
        let monday = TestFixtures.date(2024, 3, 4)
        let task = makeTask(scheduledWeekdays: [Weekday.monday.rawValue], createdAt: monday)
        dataStore.tasks = [task]

        // Dropping the task back onto the day it's already occurring on
        // should not create an override at all.
        await dataStore.rescheduleTask(task, to: monday, on: monday, calendar: utc)

        XCTAssertNil(dataStore.tasks.first?.scheduledOverrideDate)
    }

    func testRescheduleTaskOntoTodayIsNoOpForOverdueTaskShownViaCarryForward() async {
        let dataStore = DataStore.isolated()
        // Scheduled for Monday 3/4, never completed — that Monday is its
        // fixed occurrence. Ten days later it's well overdue and shown on
        // "today"'s card via carry-forward, not because today IS 3/4.
        let occurrenceDay = TestFixtures.date(2024, 3, 4)
        let today = TestFixtures.date(2024, 3, 14)
        let task = makeTask(scheduledWeekdays: [Weekday.monday.rawValue], createdAt: occurrenceDay)
        dataStore.tasks = [task]

        // Dragging the task and dropping it back onto the "today" card it's
        // already carried forward into should be a no-op, exactly like
        // dropping it back onto its raw occurrence day.
        await dataStore.rescheduleTask(task, to: today, on: today, calendar: utc)

        XCTAssertNil(dataStore.tasks.first?.scheduledOverrideDate)
    }

    func testRescheduleTaskRejectsDateBeforeToday() async {
        let dataStore = DataStore.isolated()
        let occurrenceDay = TestFixtures.date(2024, 3, 4)
        let today = TestFixtures.date(2024, 3, 14)
        let task = makeTask(scheduledWeekdays: [Weekday.monday.rawValue], createdAt: occurrenceDay)
        dataStore.tasks = [task]

        // The week view lets you browse past weeks via the date picker, but
        // rescheduling into the past isn't a supported drop target.
        let pastDay = TestFixtures.date(2024, 3, 10)
        let moved = await dataStore.rescheduleTask(task, to: pastDay, on: today, calendar: utc)

        XCTAssertFalse(moved)
        XCTAssertNil(dataStore.tasks.first?.scheduledOverrideDate)
    }

    func testUndoRestoresRescheduleOnRecurringTask() async throws {
        let dataStore = DataStore.isolated()
        let today = Calendar.current.startOfDay(for: Date())
        var task = makeTask(frequency: .weekly, createdAt: today.addingTimeInterval(-30 * 86_400))
        task.scheduledOverrideDate = today
        dataStore.tasks = [task]

        await dataStore.completeTask(task)
        XCTAssertNil(dataStore.tasks.first?.scheduledOverrideDate)
        let completion = try XCTUnwrap(dataStore.completions.first)
        await dataStore.uncompleteTask(completion)

        XCTAssertEqual(dataStore.tasks.first?.scheduledOverrideDate, today)
    }

    func testOneTimeDueDateKeepsItsDayAcrossTimeZones() throws {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let picked = try XCTUnwrap(newYork.date(from: DateComponents(year: 2026, month: 12, day: 10)))

        let stored = CalendarDay.string(for: picked, calendar: newYork)
        let readInTokyo = try XCTUnwrap(CalendarDay.date(from: stored, calendar: tokyo))

        XCTAssertEqual(stored, "2026-12-10")
        XCTAssertEqual(tokyo.dateComponents([.year, .month, .day], from: readInTokyo),
                       DateComponents(year: 2026, month: 12, day: 10))
    }

    func testTaskOverrideRoundTripsAsCalendarDay() throws {
        var task = makeTask()
        task.scheduledOverrideDate = Calendar.current.startOfDay(for: Date())
        let data = try JSONEncoder().encode(task)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains(CalendarDay.string(for: Date())))
        let decoded = try JSONDecoder().decode(HouseholdTask.self, from: data)
        XCTAssertTrue(Calendar.current.isDateInToday(try XCTUnwrap(decoded.scheduledOverrideDate)))
    }

    func testSeedOnboardingTasksKeepsSelectedCatalogAndCustomTasks() async throws {
        let dataStore = DataStore.isolated()
        let customTask = try XCTUnwrap(makeOnboardingCustomTask(named: "Polish the moon"))

        await dataStore.seedOnboardingTasks(
            recommendedTasks: [taskCatalog[0]],
            customTasks: [customTask]
        )

        XCTAssertEqual(dataStore.tasks.map(\.name), [taskCatalog[0].name, "Polish the moon"])
        XCTAssertTrue(dataStore.tasks[0].isDue(on: Date()))
        XCTAssertEqual(
            dataStore.tasks[0].scheduledOverrideDate.map { Calendar.current.isDateInToday($0) },
            true
        )
        XCTAssertNil(dataStore.tasks.last?.room)
        XCTAssertEqual(dataStore.tasks.last?.frequency, .unscheduled)
        XCTAssertNil(dataStore.tasks.last?.nextOccurrence())
    }

    func testSeedOnboardingTasksIntoExistingHouseholdOnlyAdds() async throws {
        let dataStore = DataStore.isolated()
        let existing = makeTask(frequency: .weekly)
        var duplicate = makeTask(frequency: .weekly)
        duplicate.name = "  \(taskCatalog[0].name.uppercased()) "
        dataStore.tasks = [existing, duplicate]

        await dataStore.seedOnboardingTasks(recommendedTasks: [taskCatalog[0], taskCatalog[1]])

        XCTAssertEqual(dataStore.tasks.count, 3)
        XCTAssertEqual(Array(dataStore.tasks.prefix(2)).map(\.id), [existing.id, duplicate.id])
        XCTAssertEqual(dataStore.tasks.last?.name, taskCatalog[1].name)
    }

    func testExistingUserDataBlocksBootstrapRename() {
        let dataStore = DataStore.isolated()
        XCTAssertFalse(dataStore.hasExistingUserData)
        XCTAssertTrue(dataStore.activeHouseholdIsUntouchedBootstrap)

        dataStore.tasks = [makeTask(frequency: .weekly)]
        XCTAssertTrue(dataStore.hasExistingUserData)
        XCTAssertFalse(dataStore.activeHouseholdIsUntouchedBootstrap)

        dataStore.tasks = []
        dataStore.profile.totalXP = 10
        XCTAssertTrue(dataStore.hasExistingUserData)
    }

    func testCompletingUnscheduledTaskRecordsProgressWithoutMakingItDue() async throws {
        let dataStore = DataStore.isolated()
        let task = try XCTUnwrap(makeOnboardingCustomTask(named: "Call the landlord"))
        dataStore.tasks = [task]

        await dataStore.completeTask(task)

        XCTAssertEqual(dataStore.completions.filter { $0.taskId == task.id }.count, 1)
        XCTAssertEqual(dataStore.tasks.first?.lastCompleted.map { Calendar.current.isDateInToday($0) }, true)
        XCTAssertFalse(dataStore.dueTasks.contains { $0.id == task.id })
    }

    func testNameOnlyTaskIsListedAnytimeUntilDone() async throws {
        let dataStore = DataStore.isolated()
        let task = try XCTUnwrap(makeOnboardingCustomTask(named: "Call the landlord"))
        dataStore.tasks = [task]
        XCTAssertEqual(dataStore.anytimeTasks.map(\.id), [task.id])
        XCTAssertTrue(dataStore.dueTasks.isEmpty)

        await dataStore.completeTask(task)

        XCTAssertTrue(dataStore.anytimeTasks.isEmpty)
        XCTAssertEqual(dataStore.tasks.first?.isDoneOneTime, true)
    }

    func testCloudMirrorSendsOnlyWhatChanged() {
        var mirror = CloudMirror()
        var tasks = (0..<3).map { _ in makeTask() }
        let history = tasks.map { completion(of: $0, at: Date()) }
        let profile = CloudMirror.fingerprint(of: Data("profile".utf8))
        let updatedProfile = CloudMirror.fingerprint(of: Data("xp".utf8))

        // First save: everything is new.
        let first = mirror.takeChanges(tasks: tasks, shareableCompletions: history, profileFingerprint: profile)
        XCTAssertEqual(first?.tasks.count, 3)
        XCTAssertEqual(first?.completions.count, 3)
        XCTAssertEqual(first?.profileChanged, true)

        // Nothing changed: nothing to send.
        XCTAssertNil(mirror.takeChanges(tasks: tasks, shareableCompletions: history, profileFingerprint: profile))

        // One completion: one task, one completion, the profile.
        tasks[1].lastCompleted = Date()
        let done = completion(of: tasks[1], at: Date())
        let next = mirror.takeChanges(tasks: tasks, shareableCompletions: history + [done], profileFingerprint: updatedProfile)
        XCTAssertEqual(next?.tasks.map(\.id), [tasks[1].id])
        XCTAssertEqual(next?.completions.map(\.id), [done.id])
        XCTAssertEqual(next?.profileChanged, true)

        // A record the zone no longer holds is sent again in full.
        mirror.forget([tasks[0].id])
        let resent = mirror.takeChanges(tasks: tasks, shareableCompletions: history + [done], profileFingerprint: updatedProfile)
        XCTAssertEqual(resent?.tasks.map(\.id), [tasks[0].id])
    }

    func testRemoteDeletionNeedsACompleteFetchAndSkipsPrivateTasks() {
        let kept = UUID(), deleted = UUID(), personal = UUID()
        let seen: Set<UUID> = [kept, deleted, personal]
        XCTAssertEqual(CloudMerge.remotelyDeletedIDs(seen: seen, fetched: [kept], personal: [personal]), [deleted])
        // Without a complete fetch nothing counts as deleted.
        XCTAssertEqual(CloudMerge.remotelyDeletedIDs(seen: seen, fetched: nil, personal: []), [])
        // First pull after updating: nothing seen yet, nothing deleted.
        XCTAssertEqual(CloudMerge.remotelyDeletedIDs(seen: [], fetched: [kept], personal: []), [])
    }

    func testCloudSyncStateIsKeptLocallyPerHousehold() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: root.appendingPathComponent("local"), cloudDirectory: cloud)
        let householdID = UUID()
        let state = CloudSyncState(seenRecordIDs: [UUID()], pendingDeletions: [UUID()])
        await store.saveCloudSyncState(state, for: householdID)
        let loaded = await store.loadCloudSyncState(for: householdID)
        XCTAssertEqual(loaded, state)
        // Never mirrored to iCloud Documents.
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("households").path))
    }

    func testCompleterIdentifiesMemberAndTreatsLegacyAsSelf() {
        let dataStore = DataStore.isolated()
        let task = makeTask()
        func completion(by id: UUID?) -> TaskCompletion {
            TaskCompletion(id: UUID(), taskId: task.id, taskName: task.name, completedAt: Date(),
                           xpEarned: 10, streakBonus: 0, notes: nil, profileId: id)
        }
        XCTAssertEqual(dataStore.completer(of: completion(by: nil))?.id, dataStore.profile.id)
        XCTAssertEqual(dataStore.completer(of: completion(by: dataStore.profile.id))?.id, dataStore.profile.id)
        XCTAssertNil(dataStore.completer(of: completion(by: UUID())))
    }

    func testCelebrationsQueueToastThenBiggerMomentsInOrder() {
        XCTAssertEqual(
            CelebrationType.sequence(xpGained: 25, previousLevel: 4, newLevel: 5, newAchievementName: "Tidy", previousStreak: 6, streak: 7),
            [.taskComplete(xp: 25), .levelUp(5), .achievement("Tidy"), .streakMilestone(7)]
        )
        XCTAssertEqual(
            CelebrationType.sequence(xpGained: 10, previousLevel: 4, newLevel: 4, newAchievementName: nil, previousStreak: 2, streak: 2),
            [.taskComplete(xp: 10)]
        )
        // A later completion on the day a milestone was reached doesn't
        // celebrate it again.
        XCTAssertEqual(
            CelebrationType.sequence(xpGained: 10, previousLevel: 4, newLevel: 4, newAchievementName: nil, previousStreak: 3, streak: 3),
            [.taskComplete(xp: 10)]
        )
    }

    func testCompletionQueuesCelebrationAndDismissRemovesIt() async throws {
        let dataStore = DataStore.isolated()
        let task = makeTask(frequency: .daily)
        dataStore.tasks = [task]
        await dataStore.completeTask(task)
        let first = try XCTUnwrap(dataStore.currentCelebration)
        XCTAssertTrue(first.type.isToast)
        dataStore.dismissCelebration(first.id)
        XCTAssertNotEqual(dataStore.currentCelebration?.id, first.id)
    }

    func testDoubleTapCompletesOnceEvenWithMatchingTaskInAnotherHousehold() async throws {
        let dataStore = DataStore.isolated()
        let tapTime = TestFixtures.date(2024, 3, 4)
        let task = makeTask(frequency: .daily, createdAt: tapTime)
        dataStore.tasks = [task]
        let otherHome = TestFixtures.completion(
            taskId: task.id, at: tapTime, profileId: dataStore.profile.id, householdId: UUID()
        )
        dataStore.completions = [otherHome]

        async let first: Void = dataStore.completeTask(task, at: tapTime)
        async let second: Void = dataStore.completeTask(task, at: tapTime)
        _ = await (first, second)

        XCTAssertEqual(dataStore.activeHouseholdCompletions.count, 1)
        XCTAssertEqual(dataStore.completions.filter { $0.householdId == otherHome.householdId }.map(\.id), [otherHome.id])
    }

    func testCompletionUsesTapTimeForDuplicateWindowAndRewards() async {
        let dataStore = DataStore.isolated()
        // The actions happened before processing. The second tap is inside the
        // window, and the third is exactly at its boundary from the first tap.
        let firstTap = TestFixtures.date(2024, 3, 4)
        let laterTap = firstTap.addingTimeInterval(2)
        let task = makeTask(frequency: .unscheduled, scheduledWeekdays: [], createdAt: firstTap)
        dataStore.tasks = [task]

        await dataStore.completeTask(task, at: firstTap)
        await dataStore.completeTask(task, at: firstTap.addingTimeInterval(1))

        XCTAssertEqual(dataStore.activeHouseholdCompletions.map(\.completedAt), [firstTap])
        XCTAssertEqual(dataStore.profile.totalTasksCompleted, 1)
        XCTAssertEqual(dataStore.profile.totalXP, task.xpReward)

        await dataStore.completeTask(task, at: laterTap)

        XCTAssertEqual(dataStore.activeHouseholdCompletions.map(\.completedAt), [laterTap, firstTap])
        XCTAssertEqual(dataStore.tasks.first?.lastCompleted, laterTap)
        XCTAssertEqual(dataStore.profile.totalTasksCompleted, 2)
        XCTAssertEqual(dataStore.profile.totalXP, task.xpReward + RewardEngine.repeatCompletionXP)
    }

    func testDuplicateCompletionWindowIsPerTaskPersonAndHousehold() {
        let task = makeTask()
        let me = UUID()
        let home = UUID()
        let now = Date()
        let mine = TestFixtures.completion(taskId: task.id, at: now, profileId: me, householdId: home)
        let legacy = TestFixtures.completion(taskId: task.id, at: now)
        XCTAssertTrue(DataStore.isDuplicateCompletion(of: task.id, by: me, in: home, at: now.addingTimeInterval(1), among: [mine]))
        XCTAssertTrue(DataStore.isDuplicateCompletion(of: task.id, by: me, in: home, at: now, among: [legacy]))
        XCTAssertFalse(DataStore.isDuplicateCompletion(of: task.id, by: me, in: UUID(), at: now, among: [mine]))
        XCTAssertFalse(DataStore.isDuplicateCompletion(of: task.id, by: me, in: home, at: now.addingTimeInterval(5), among: [mine]))
        XCTAssertFalse(DataStore.isDuplicateCompletion(of: task.id, by: UUID(), in: home, at: now, among: [mine]))
        XCTAssertFalse(DataStore.isDuplicateCompletion(of: UUID(), by: me, in: home, at: now, among: [mine]))
    }

    func testRecentTaskHistoryUsesNewestRecordsFromTheActiveHouseholdAndLegacy() {
        let dataStore = DataStore.isolated()
        let task = makeTask()
        dataStore.tasks = [task]
        let now = TestFixtures.date(2026, 1, 3)
        let own = (1...21).map { offset in
            TestFixtures.completion(
                taskId: task.id, at: now.addingTimeInterval(-Double(offset)), householdId: dataStore.activeHouseholdId
            )
        }
        let otherHome = TestFixtures.completion(taskId: task.id, at: now.addingTimeInterval(1), householdId: UUID())
        let otherTask = TestFixtures.completion(at: now, householdId: dataStore.activeHouseholdId)
        let legacy = TestFixtures.completion(taskId: task.id, at: now)
        dataStore.completions = Array(own.reversed()) + [otherHome, otherTask, legacy]

        let recent = dataStore.recentCompletions(for: task.id)

        XCTAssertEqual(recent.map(\.id), [legacy.id] + own.prefix(19).map(\.id))
    }

    func testUnscheduledTaskDoesNotBlockRecurringConsistencyBonuses() async throws {
        let dataStore = DataStore.isolated()
        let recurringTask = makeTask(frequency: .daily)
        let unscheduledTask = try XCTUnwrap(makeOnboardingCustomTask(named: "Organize someday"))
        dataStore.tasks = [recurringTask, unscheduledTask]

        await dataStore.completeTask(recurringTask)

        let completion = try XCTUnwrap(dataStore.completions.first)
        XCTAssertEqual(Set(completion.periodBonuses?.keys.map { $0 } ?? []), ["daily", "weekly", "monthly"])
        XCTAssertFalse(dataStore.completions.contains { $0.taskId == unscheduledTask.id })
    }

    func testCompletingOnlyUnscheduledWorkDoesNotAwardConsistencyBonuses() async throws {
        let dataStore = DataStore.isolated()
        let task = try XCTUnwrap(makeOnboardingCustomTask(named: "Organize someday"))
        dataStore.tasks = [task]

        await dataStore.completeTask(task)

        XCTAssertNil(dataStore.completions.first?.periodBonuses)
    }

    func testCompletingOneTimeDueWorkAwardsOnlyTheDailyClearBonus() async throws {
        let dataStore = DataStore.isolated()
        var task = try XCTUnwrap(makeOnboardingCustomTask(named: "Call the landlord"))
        task.scheduledOverrideDate = Date()
        dataStore.tasks = [task]

        await dataStore.completeTask(task)

        XCTAssertEqual(
            Set(dataStore.completions.first?.periodBonuses?.keys.map { $0 } ?? []),
            ["daily"]
        )
        XCTAssertNil(dataStore.tasks.first?.scheduledOverrideDate)
    }

    func testUndoOneTimeCompletionUsesLegacyHistoryAndIgnoresAnotherHouseholdsNewerCompletion() async throws {
        let store = TaskStore()
        let dataStore = DataStore.isolated(store: store)
        await dataStore.createHousehold(name: "Other Home")
        let otherHomeID = dataStore.activeHouseholdId
        await dataStore.createHousehold(name: "Active Home")
        var task = try XCTUnwrap(makeOnboardingCustomTask(named: "Call the landlord"))
        let calendar = Calendar.current
        let dueDate = calendar.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: dueDate))
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: dueDate))
        task.scheduledOverrideDate = dueDate
        dataStore.tasks = [task]

        await dataStore.completeTask(task)
        let completion = try XCTUnwrap(dataStore.completions.first)
        XCTAssertEqual(completion.oneTimeDueDate, dueDate)
        let legacy = TestFixtures.completion(taskId: task.id, at: yesterday)
        let laterToday = completion.completedAt.addingTimeInterval(tomorrow.timeIntervalSince(completion.completedAt) / 2)
        let otherHome = TestFixtures.completion(
            taskId: task.id, at: laterToday,
            profileId: dataStore.profile.id, householdId: otherHomeID
        )
        dataStore.completions = [otherHome, completion, legacy]

        await dataStore.uncompleteTask(completion)

        XCTAssertEqual(dataStore.tasks.first?.lastCompleted, legacy.completedAt)
        XCTAssertEqual(dataStore.tasks.first?.scheduledOverrideDate, dueDate)
        XCTAssertTrue(dataStore.tasks.first?.isDue(on: Date()) == true)
        XCTAssertEqual(dataStore.completions.map(\.id), [otherHome.id, legacy.id])
        XCTAssertEqual(dataStore.profile.currentStreak, 2, "The other home's completion still counts toward the profile streak")
        let persisted = await store.loadCompletions(mirrors: [dataStore.activeHouseholdId: .all, otherHomeID: .all])
        XCTAssertEqual(Set(persisted.map(\.id)), [otherHome.id, legacy.id])
        XCTAssertEqual(persisted.first { $0.id == otherHome.id }?.householdId, otherHomeID)
    }

    func testUndoRecurringCompletionPreservesOneTimeDateAddedLater() async throws {
        let dataStore = DataStore.isolated()
        let task = makeTask(frequency: .weekly)
        dataStore.tasks = [task]

        await dataStore.completeTask(task)
        let completion = try XCTUnwrap(dataStore.completions.first)
        XCTAssertNil(completion.oneTimeDueDate)

        let dueDate = Calendar.current.startOfDay(for: Date().addingTimeInterval(86_400))
        var edited = try XCTUnwrap(dataStore.tasks.first)
        edited.frequency = .unscheduled
        edited.scheduledWeekdays = []
        edited.scheduledOverrideDate = dueDate
        await dataStore.updateTask(edited)

        await dataStore.uncompleteTask(completion)

        XCTAssertEqual(dataStore.tasks.first?.scheduledOverrideDate, dueDate)
    }

    func testRoomGroupingDeduplicatesCaseAndDiacriticVariants() {
        let dataStore = DataStore.isolated()
        var first = makeTask()
        first.room = "Café"
        var second = makeTask()
        second.room = "cafe"
        dataStore.tasks = [first, second]

        XCTAssertEqual(dataStore.tasksByRoom.count, 1)
        XCTAssertEqual(dataStore.tasksByRoom.values.first?.count, 2)
        XCTAssertEqual(HouseholdTask.distinctRooms(["Kitchen", "kitchen", nil]), ["Kitchen"])
    }

    func testAddingPersonalTaskAssignsItToCurrentProfile() async {
        let dataStore = DataStore.isolated()
        var task = makeTask()
        task.isPersonal = true
        task.defaultAssigneeId = UUID()

        await dataStore.addCustomTask(task)

        XCTAssertEqual(dataStore.tasks.first?.defaultAssigneeId, dataStore.profile.id)
        XCTAssertTrue(dataStore.tasks.first?.isPersonal == true)
    }

    func testUpdatingPersonalTaskCannotAssignItToHousemate() async {
        let dataStore = DataStore.isolated()
        let original = makeTask()
        dataStore.tasks = [original]

        var updated = original
        updated.isPersonal = true
        updated.defaultAssigneeId = UUID()
        await dataStore.updateTask(updated)

        XCTAssertEqual(dataStore.tasks.first?.defaultAssigneeId, dataStore.profile.id)
    }

    func testLoadDoesNotRewriteUnattributableLegacyCompletions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = TaskStore(directory: root)
        let home = Household.newLocal(name: "Home", members: [])
        // Its task was deleted long ago, so no household can claim it.
        let orphan = TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Gone", completedAt: Date(),
            xpEarned: 10, streakBonus: 0, notes: nil, profileId: nil
        )
        await storage.saveCompletions([orphan], mirrors: [:])
        try await storage.saveHouseholdIndexReliably(HouseholdIndex(
            households: [home], activeHouseholdId: home.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        let completionsFile = root.appendingPathComponent("completions.json")
        let past = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: completionsFile.path)

        await DataStore.isolated(store: storage).load()

        let modified = try FileManager.default.attributesOfItem(atPath: completionsFile.path)[.modificationDate] as? Date
        XCTAssertEqual(modified, past)
    }

    func testJoinedMemberCanChangeScopeAndPersonalCompletionStaysOffLeaderboard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = TaskStore(directory: root)
        let profile = UserProfile()
        let home = Household.newJoined(
            name: "Shared home", members: [profile, UserProfile()],
            zoneName: "scope-test", ownerUserRecordName: "owner"
        )
        let original = makeTask()
        await storage.saveProfile(profile)
        await storage.saveTasks([original], for: home.id, mirror: .all)
        try await storage.saveHouseholdIndexReliably(HouseholdIndex(
            households: [home], activeHouseholdId: home.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        let dataStore = DataStore.isolated(store: storage)
        await dataStore.load()
        XCTAssertFalse(dataStore.activeHousehold.ownerIsCurrentUser)

        var edited = try XCTUnwrap(dataStore.tasks.first)
        edited.isPersonal = true
        edited.defaultAssigneeId = UUID()
        await dataStore.updateTask(edited)
        let personal = try XCTUnwrap(dataStore.tasks.first)
        XCTAssertTrue(personal.isPersonal)
        XCTAssertEqual(personal.defaultAssigneeId, profile.id)

        await dataStore.completeTask(personal)
        XCTAssertTrue(dataStore.completions.contains { $0.taskId == personal.id })
        XCTAssertGreaterThan(dataStore.profile.totalXP, profile.totalXP)
        XCTAssertTrue(dataStore.householdContributions.isEmpty)
        XCTAssertTrue(dataStore.weeklyLeaderboard.allSatisfy { $0.taskCount == 0 && $0.weeklyXP == 0 })

        let reloaded = DataStore.isolated(store: storage)
        await reloaded.load()
        XCTAssertTrue(reloaded.tasks.first?.isPersonal == true)
        XCTAssertEqual(reloaded.tasks.first?.defaultAssigneeId, profile.id)
        XCTAssertTrue(reloaded.householdContributions.isEmpty)

        var householdTask = try XCTUnwrap(reloaded.tasks.first)
        householdTask.isPersonal = false
        await reloaded.updateTask(householdTask)
        XCTAssertFalse(reloaded.tasks.first?.isPersonal == true)
        XCTAssertTrue(reloaded.completions.allSatisfy(\.isPersonal), "Earlier personal completions stay personal")
    }

    /// Older builds kept a task's privacy in id sets in households.json.
    /// The first load marks those tasks' completions personal (and this
    /// household's completions of its personal tasks), then drops the sets.
    func testLoadMigratesLegacyPrivateTaskIDsOntoCompletions() async throws {
        let root = try temporaryDirectory()
        let storage = TaskStore(directory: root)
        let home = Household.newLocal(name: "Home", members: [UserProfile()])
        let other = UUID()
        var journal = makeTask()
        journal.isPersonal = true
        let (legacyPrivate, orphaned, shared) = (UUID(), UUID(), makeTask())
        await storage.saveTasks([journal, shared], for: home.id, mirror: .all)
        try await storage.saveHouseholdIndexReliably(HouseholdIndex(
            households: [home], activeHouseholdId: home.id, schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        let indexURL = root.appendingPathComponent("households.json")
        var index = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any])
        var households = try XCTUnwrap(index["households"] as? [[String: Any]])
        households[0]["personalTaskIDs"] = [legacyPrivate.uuidString]
        index["households"] = households
        index["orphanedPersonalTaskIDs"] = [orphaned.uuidString]
        try JSONSerialization.data(withJSONObject: index).write(to: indexURL)

        let history = [
            TestFixtures.completion(taskId: legacyPrivate, householdId: home.id),
            TestFixtures.completion(taskId: orphaned, householdId: other),
            TestFixtures.completion(taskId: journal.id, householdId: home.id),
            TestFixtures.completion(taskId: journal.id, householdId: other),
            TestFixtures.completion(taskId: shared.id, householdId: home.id),
        ]
        await storage.saveCompletions(history, mirrors: [home.id: .all])

        let dataStore = DataStore.isolated(store: storage)
        await dataStore.load()

        let personal = Dictionary(uniqueKeysWithValues: dataStore.completions.map { ($0.id, $0.isPersonal) })
        XCTAssertEqual(history.map { personal[$0.id] }, [true, true, true, false, false],
                       "Legacy ids mark every household's history; a personal task marks only its own home's")
        let written = try String(contentsOf: indexURL, encoding: .utf8)
        XCTAssertFalse(written.contains("personalTaskIDs"))
        XCTAssertFalse(written.contains("orphanedPersonalTaskIDs"))

        let reloaded = DataStore.isolated(store: storage)
        await reloaded.load()
        XCTAssertEqual(Set(reloaded.completions.filter(\.isPersonal).map(\.id)), Set(history.prefix(3).map(\.id)),
                       "The marks were saved")
    }

    func testAPersonalTasksCompletionsStayPersonalAfterTheTaskIsDeleted() async throws {
        let dataStore = DataStore.isolated()
        await dataStore.createHousehold(name: "Personal task test")

        var task = makeTask()
        task.isPersonal = true
        await dataStore.addCustomTask(task)
        let storedTask = try XCTUnwrap(dataStore.tasks.first)
        await dataStore.completeTask(storedTask)
        await dataStore.deleteTask(storedTask)

        XCTAssertEqual(dataStore.completions.map(\.isPersonal), [true])
        XCTAssertTrue(dataStore.householdContributions.isEmpty)
    }

    func testAPersonalTaskMadeSharedAgainKeepsItsHistoryPersonal() async throws {
        let dataStore = DataStore.isolated()
        await dataStore.createHousehold(name: "Scope transition test")

        var task = makeTask()
        task.isPersonal = true
        await dataStore.addCustomTask(task)
        var householdTask = try XCTUnwrap(dataStore.tasks.first)
        await dataStore.completeTask(householdTask)

        householdTask.isPersonal = false
        await dataStore.updateTask(householdTask)
        let shared = try XCTUnwrap(dataStore.tasks.first)

        XCTAssertFalse(shared.isPersonal)
        XCTAssertEqual(dataStore.completions.map(\.isPersonal), [true])
    }

    func testResolveNameClashUsesTrimmedCaseInsensitiveComparison() async {
        let dataStore = DataStore.isolated()
        dataStore.pendingNameClash = DataStore.NameClash(
            householdName: "Maple House",
            existingNames: ["Alex"],
            currentName: "Player"
        )

        await dataStore.resolveNameClash(with: "  aLeX  ")
        XCTAssertNotNil(dataStore.pendingNameClash)

        await dataStore.resolveNameClash(with: "Taylor")
        XCTAssertNil(dataStore.pendingNameClash)
        XCTAssertEqual(dataStore.profile.name, "Taylor")
    }

    // MARK: - completeTask / uncompleteTask (Dashboard's Completed Tasks undo, issue #16)

    func testUncompleteTaskReversesXPCoinsAndCompletionCount() async {
        let dataStore = DataStore.isolated()
        let task = makeTask(frequency: .daily)
        // A second, never-completed due task keeps `dueTasks` non-empty so
        // completing `task` doesn't also trigger the daily consistency
        // bonus (see `testUncompleteTaskReversesPeriodBonus...` below) —
        // this test is only about the base per-completion XP/coins/count.
        var decoy = makeTask(frequency: .daily)
        decoy.name = "Decoy — stays due"
        dataStore.tasks = [task, decoy]

        await dataStore.completeTask(task)
        let completion = try! XCTUnwrap(dataStore.completions.first)
        let xpAfterComplete = dataStore.profile.totalXP
        let coinsAfterComplete = dataStore.profile.coins
        XCTAssertEqual(xpAfterComplete, completion.totalXP)
        XCTAssertEqual(dataStore.profile.totalTasksCompleted, 1)
        XCTAssertNil(completion.periodBonuses)

        await dataStore.uncompleteTask(completion)

        XCTAssertTrue(dataStore.completions.isEmpty)
        XCTAssertEqual(dataStore.profile.totalXP, xpAfterComplete - completion.totalXP)
        XCTAssertEqual(dataStore.profile.coins, coinsAfterComplete - completion.totalXP)
        XCTAssertEqual(dataStore.profile.totalTasksCompleted, 0)
        XCTAssertNil(dataStore.tasks.first?.lastCompleted)
    }

    func testUncompleteTaskReversesPeriodBonusesAndAllowsReearningThem() async {
        let dataStore = DataStore.isolated()
        let task = makeTask(frequency: .daily)
        dataStore.tasks = [task]

        // Completing the household's only active task simultaneously clears
        // the day, the week, and the month, earning all three consistency
        // bonuses on top of the completion's own XP — this is the exact
        // scenario issue #16's review turned up as a permanent XP leak:
        // undoing this completion must claw every one of those bonuses back
        // too, not just the completion's own XP.
        await dataStore.completeTask(task)
        let completion = try! XCTUnwrap(dataStore.completions.first)
        let periodBonuses = try! XCTUnwrap(completion.periodBonuses)
        XCTAssertEqual(Set(periodBonuses.keys), ["daily", "weekly", "monthly"])
        let periodBonusTotal = periodBonuses.values.reduce(0, +)
        XCTAssertGreaterThan(periodBonusTotal, 0)
        let xpAfterComplete = dataStore.profile.totalXP
        XCTAssertEqual(xpAfterComplete, completion.totalXP + periodBonusTotal)

        await dataStore.uncompleteTask(completion)

        XCTAssertEqual(dataStore.profile.totalXP, xpAfterComplete - completion.totalXP - periodBonusTotal)

        // Every "already awarded" gate must also be cleared — otherwise
        // completing the task again for real would silently grant none of
        // these bonuses.
        await dataStore.completeTask(task)
        let secondCompletion = try! XCTUnwrap(dataStore.completions.first)
        XCTAssertEqual(secondCompletion.periodBonuses?.values.reduce(0, +), periodBonusTotal)
    }

    func testUncompleteTaskUnwindsStreakWhenItWasTodaysOnlyCompletion() async {
        let dataStore = DataStore.isolated()
        let task = makeTask(frequency: .daily)
        dataStore.tasks = [task]

        await dataStore.completeTask(task)
        XCTAssertEqual(dataStore.profile.currentStreak, 1)
        let completion = try! XCTUnwrap(dataStore.completions.first)

        await dataStore.uncompleteTask(completion)

        XCTAssertEqual(dataStore.profile.currentStreak, 0)
        XCTAssertNil(dataStore.profile.lastActiveDate)
    }

    func testUncompleteTaskLeavesStreakAloneWhenOtherCompletionsRemainToday() async {
        let dataStore = DataStore.isolated()
        let taskA = makeTask(frequency: .daily)
        var taskB = makeTask(frequency: .daily)
        taskB.name = "Task B"
        dataStore.tasks = [taskA, taskB]

        await dataStore.completeTask(taskA)
        await dataStore.completeTask(taskB)
        XCTAssertEqual(dataStore.profile.currentStreak, 1)

        let completionA = try! XCTUnwrap(dataStore.completions.first { $0.taskId == taskA.id })
        await dataStore.uncompleteTask(completionA)

        // Task B is still completed today, so today still counts as active.
        XCTAssertEqual(dataStore.profile.currentStreak, 1)
        XCTAssertEqual(dataStore.completions.count, 1)
    }

    // MARK: - CloudKit cleanup gating (householdCloudKitCleanupTargets)
    //
    // This decision — which households need CloudKit cleanup before local
    // deletion — has been wrong three times: first gating on the device-wide
    // `isHouseholdSharingEnabled` flag alone (blocks deleting any OTHER,
    // never-shared household behind a flag that never clears), then gating
    // on `household.shareRecordName != nil` alone (silently skips cleanup
    // for households shared under a pre-this-feature build, which never
    // persisted that field — stranding a real collaborator), then narrowing
    // the fallback to `isHouseholdSharingEnabled` again (that flag is local
    // UserDefaults, not synced via iCloud, so a second device or a reinstall
    // starts with it unset even for a household genuinely shared elsewhere —
    // same stranding bug, different trigger). Tested here directly against
    // the pure function, not through `deleteHousehold`, because the
    // ambiguous case legitimately calls `ckSync.setup()`, which traps on an
    // unsigned test build — see `CloudKitIntegrationTests`.

    func testCloudKitCleanupTargetsFlagsUnconfirmedOwnedHouseholdsAsAmbiguousRegardlessOfDeviceFlag() async {
        let dataStore = DataStore.isolated()
        await dataStore.createHousehold(name: "First")
        await dataStore.createHousehold(name: "Second")
        let households = dataStore.listHouseholds()
        XCTAssertEqual(households.count, 2)

        // isHouseholdSharingEnabled is per-device UserDefaults and is never
        // set here — but it must NOT gate whether the ambiguous check even
        // happens: a household actually shared from another device (or
        // under a pre-this-feature build) would read exactly this same
        // local state, so both households must land in `ambiguous` for
        // `removeCloudKitDataBeforeLocalDeletion`'s best-effort check to
        // ever get a chance to run.
        let targets = dataStore.householdCloudKitCleanupTargets(from: households)
        XCTAssertTrue(targets.confirmed.isEmpty)
        XCTAssertEqual(Set(targets.ambiguous.map(\.id)), Set(households.map(\.id)))
    }

    func testCloudKitCleanupTargetsConfirmsHouseholdWithShareRecordNameWithoutAmbiguity() async throws {
        let dataStore = DataStore.isolated()
        await dataStore.createHousehold(name: "First")
        var household = try XCTUnwrap(dataStore.listHouseholds().first)
        household.shareRecordName = "cloudkit.share.record"

        let targets = dataStore.householdCloudKitCleanupTargets(from: [household])
        XCTAssertEqual(targets.confirmed.map(\.id), [household.id])
        XCTAssertTrue(targets.ambiguous.isEmpty)
    }

    func testCloudKitCleanupTargetsConfirmsJoinedHouseholdWithoutAmbiguity() async {
        let dataStore = DataStore.isolated()
        // A joined household only exists because it was shared with this
        // device — cleanup always applies, with no dependence on
        // shareRecordName or the device-wide sharing flag.
        let joined = Household.newJoined(
            name: "Shared", members: [], zoneName: "Household-owner-zone", ownerUserRecordName: "owner"
        )

        let targets = dataStore.householdCloudKitCleanupTargets(from: [joined])
        XCTAssertEqual(targets.confirmed.map(\.id), [joined.id])
        XCTAssertTrue(targets.ambiguous.isEmpty)
    }

    func testResetAllClearsZoneCachesCoordinatorsInMemoryStateAndNotifications() async throws {
        let localDir = try temporaryDirectory()
        let cloudDir = try temporaryDirectory()
        let zoneCacheDir = try temporaryDirectory()
        let store = TaskStore(directory: localDir, cloudDirectory: cloudDir)
        let ckSync = CloudKitSync(
            owned: FakeRecordDatabase(),
            joined: FakeRecordDatabase(),
            zoneCacheDirectory: zoneCacheDir
        )
        let dataStore = DataStore.isolated(store: store, ckSync: ckSync)
        await dataStore.load()

        let previousHouseholdID = dataStore.activeHouseholdId

        // Seed an orphaned CloudKit zone cache file for a zone not in householdIndex.
        let orphanZoneFile = zoneCacheDir.appendingPathComponent("removed-owner%7Cold-zone.plist")
        try Data("cached".utf8).write(to: orphanZoneFile)

        // Seed HouseholdSyncCoordinator state.
        await dataStore.cloudSync.queueDeletion(of: [UUID()], in: previousHouseholdID)
        await dataStore.cloudSync.recordShareSnapshot(
            of: previousHouseholdID,
            tasks: [],
            completionIDs: [],
            profile: dataStore.profile,
            supplyStock: ["Soap": .low]
        )

        // Seed HouseholdInvitationCoordinator state (pending, queued, linkError).
        let shareInfo = HouseholdShareInfo(
            shareRecordName: "share-1",
            zoneName: "Household-1",
            ownerUserRecordName: "_owner",
            title: "Home 1",
            inviterName: "Alex"
        )
        dataStore.invitations.stage(.init(
            id: "inv-1", householdName: "Home 1", inviterName: "Alex",
            existingHouseholdID: nil, info: shareInfo, accept: { shareInfo }
        ))
        dataStore.invitations.stage(.init(
            id: "inv-2", householdName: "Home 2", inviterName: "Sam",
            existingHouseholdID: nil, info: shareInfo, accept: { shareInfo }
        ))
        dataStore.invitationLinkError = HouseholdShareDiagnostic(
            message: "Link failed", code: "ERR", technicalDetails: "detail"
        )

        // Seed transient in-memory DataStore state.
        dataStore.householdActivityFeed = [
            HouseholdActivity(
                profileId: UUID(), profileName: "Alex", avatarState: AvatarState(),
                event: .completedTask(name: "Dishes", xp: 10), timestamp: Date()
            )
        ]
        dataStore.pendingNameClash = DataStore.NameClash(
            householdName: "Home", existingNames: ["Alex"], currentName: "Alex"
        )
        dataStore.celebrationQueue = [Celebration(type: .levelUp(2))]
        dataStore.lostAccessHouseholdIDs = [UUID()]
        dataStore.cloudSyncProblems[dataStore.activeHouseholdId] = .unreachable

        // Seed NotificationManager streak state.
        let notificationManager = NotificationManager(
            defaults: try freshPreferences(), center: NotificationPlanTests.FakeCenter()
        )
        notificationManager.syncStreakReminder(streak: 5, lastActiveDate: Date())
        XCTAssertEqual(notificationManager.streakSnapshot.streak, 5)
        XCTAssertNotNil(notificationManager.appliedStreakPlan)
        dataStore.configure(notificationManager: notificationManager)

        try await dataStore.resetAll()

        let remainingZoneCaches = try FileManager.default.contentsOfDirectory(
            at: zoneCacheDir,
            includingPropertiesForKeys: nil
        )
        XCTAssertTrue(remainingZoneCaches.isEmpty, "All CloudKitZoneCache files should be wiped on reset")
        XCTAssertTrue(dataStore.householdActivityFeed.isEmpty)
        XCTAssertNil(dataStore.pendingNameClash)
        XCTAssertTrue(dataStore.celebrationQueue.isEmpty)
        XCTAssertTrue(dataStore.lostAccessHouseholdIDs.isEmpty)
        XCTAssertTrue(dataStore.cloudSyncProblems.isEmpty)
        XCTAssertNil(dataStore.pendingHouseholdInvitation)
        XCTAssertNil(dataStore.invitationLinkError)

        // Declining after reset confirms the queued invitation was also cleared.
        dataStore.invitations.decline()
        XCTAssertNil(dataStore.pendingHouseholdInvitation)

        // CloudSyncCoordinator state for the previous household was cleared.
        let syncStateAfterReset = await dataStore.cloudSync.syncState(for: previousHouseholdID)
        XCTAssertTrue(syncStateAfterReset.pendingDeletions.isEmpty)

        // NotificationManager streak state was reset.
        XCTAssertEqual(notificationManager.streakSnapshot.streak, 0)
        XCTAssertNil(notificationManager.streakSnapshot.lastActiveDate)
        XCTAssertNil(notificationManager.appliedStreakPlan)
    }
}
