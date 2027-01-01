import XCTest
import UserNotifications
@testable import ADultingHD

final class NotificationPlanTests: XCTestCase {
    private let due = Date(timeIntervalSince1970: 1_700_000_000)

    func testNoTaskAlertWhenPerTaskAlertsAreOff() {
        XCTAssertNil(NotificationManager.taskReminderComponents(dueDate: due, alertsEnabled: false, hour: 9, minute: 0))
    }

    func testNoTaskAlertWithoutDueDate() {
        XCTAssertNil(NotificationManager.taskReminderComponents(dueDate: nil, alertsEnabled: true, hour: 9, minute: 0))
    }

    func testTaskAlertFiresOnDueDayAtReminderTime() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let components = NotificationManager.taskReminderComponents(dueDate: due, alertsEnabled: true, hour: 7, minute: 30, calendar: utc)
        XCTAssertEqual(components?.day, utc.component(.day, from: due))
        XCTAssertEqual(components?.hour, 7)
        XCTAssertEqual(components?.minute, 30)
    }

    private func task(_ name: String) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: name, description: "", frequency: .unscheduled,
            estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true,
            scheduledOverrideDate: TestFixtures.date(2099, 2, 10)
        )
    }

    @MainActor
    private func changes(
        _ tasks: [HouseholdTask], pending: [UNNotificationRequest] = [],
        authorized: Bool = true, enabled: Bool = true, hour: Int = 9, minute: Int = 0
    ) -> (remove: [String], add: [UNNotificationRequest]) {
        NotificationManager.taskReminderChanges(
            pending: pending, tasks: tasks, authorized: authorized, enabled: enabled, hour: hour, minute: minute
        )
    }

    @MainActor
    func testSwitchingHomesReplacesOnlyTaskAlerts() {
        let old = task("Dishes"), new = task("Groceries")
        let unrelated = ["daily_reminder", "streak_reminder", "household_123"].map {
            UNNotificationRequest(identifier: $0, content: UNMutableNotificationContent(), trigger: nil)
        }
        let pending = changes([old]).add + unrelated
        let switched = changes([new], pending: pending)
        XCTAssertEqual(switched.remove, ["task_\(old.id.uuidString)"])
        XCTAssertEqual(switched.add.map(\.identifier), ["task_\(new.id.uuidString)"])
        XCTAssertEqual(changes([], pending: pending).remove, switched.remove)
    }

    @MainActor
    func testReloadRemovesPausedDeletedAndUnscheduledTasksAndKeepsMatchingRequests() {
        let kept = task("Dishes"), deleted = task("Groceries")
        var paused = task("Laundry"), unscheduled = task("Journal")
        let pending = changes([kept, deleted, paused, unscheduled]).add
        paused.isActive = false
        unscheduled.scheduledOverrideDate = nil
        let reload = changes([kept, paused, unscheduled], pending: pending)
        XCTAssertTrue(reload.add.isEmpty)
        XCTAssertEqual(Set(reload.remove), Set([deleted, paused, unscheduled].map { "task_\($0.id.uuidString)" }))
    }

    @MainActor
    func testReloadDoesNotResubmitAnAlreadyElapsedOccurrence() {
        var chore = task("Dishes")
        chore.scheduledOverrideDate = due
        XCTAssertTrue(changes([chore]).add.isEmpty)
    }

    @MainActor
    func testSameIDReplacesChangedTextAndTriggerWithoutCancellingFirst() throws {
        var chore = task("Dishes")
        let pending = changes([chore]).add
        chore.name = "Unload dishwasher"
        let renamed = changes([chore], pending: pending)
        XCTAssertTrue(renamed.remove.isEmpty)
        XCTAssertEqual(renamed.add.first?.content.title, "Unload dishwasher is due!")
        chore.room = "Kitchen"
        let edited = changes([chore], pending: renamed.add)
        XCTAssertTrue(try XCTUnwrap(edited.add.first).content.body.hasPrefix("Kitchen task"))
        chore.scheduledOverrideDate = TestFixtures.date(2099, 2, 11)
        let moved = changes([chore], pending: edited.add)
        XCTAssertEqual(moved.add.count, 1)
        let retimed = changes([chore], pending: moved.add, hour: 11, minute: 45)
        let trigger = try XCTUnwrap(retimed.add.first?.trigger as? UNCalendarNotificationTrigger)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.dateComponents.hour, 11)
        XCTAssertEqual(trigger.dateComponents.minute, 45)
    }

    @MainActor
    func testPermissionAndOptInEachGateSchedulingAndCleanup() {
        let tasks = [task("Dishes")]
        let pending = changes(tasks).add
        for off in [changes(tasks, pending: pending, authorized: false), changes(tasks, pending: pending, enabled: false)] {
            XCTAssertTrue(off.add.isEmpty)
            XCTAssertEqual(off.remove, ["task_\(tasks[0].id.uuidString)"])
        }
        let stillPending = changes(tasks, pending: pending)
        XCTAssertTrue(stillPending.remove.isEmpty)
        XCTAssertTrue(stillPending.add.isEmpty)
        XCTAssertEqual(changes(tasks).add.count, 1)
    }

    @MainActor
    func testTaskAlertsDefaultOffForNewInstallsAndOnForExistingOnes() throws {
        let newSuite = "test-\(UUID().uuidString)"
        let newInstall = try XCTUnwrap(UserDefaults(suiteName: newSuite))
        defer { newInstall.removePersistentDomain(forName: newSuite) }
        XCTAssertFalse(NotificationManager.initialTaskDueAlertsEnabled(defaults: newInstall))

        let oldSuite = "test-\(UUID().uuidString)"
        let existing = try XCTUnwrap(UserDefaults(suiteName: oldSuite))
        defer { existing.removePersistentDomain(forName: oldSuite) }
        existing.set(true, forKey: PrefKey.hasCompletedOnboarding)
        XCTAssertTrue(NotificationManager.initialTaskDueAlertsEnabled(defaults: existing))
        // Decided once: a later onboarding flag change doesn't flip it.
        newInstall.set(true, forKey: PrefKey.hasCompletedOnboarding)
        XCTAssertFalse(NotificationManager.initialTaskDueAlertsEnabled(defaults: newInstall))
    }

    // MARK: - Daily reminder and reset

    final class FakeCenter: NotificationScheduling, @unchecked Sendable {
        private(set) var pending: [String: UNNotificationRequest] = [:]

        func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?) {
            pending[request.identifier] = request
        }
        func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
            identifiers.forEach { pending[$0] = nil }
        }
        func removeAllPendingNotificationRequests() { pending = [:] }
        func removeAllDeliveredNotifications() {}
        func pendingNotificationRequests() async -> [UNNotificationRequest] { Array(pending.values) }
    }

    private func pendingDailyTrigger(_ center: FakeCenter) -> DateComponents? {
        (center.pending["daily_reminder"]?.trigger as? UNCalendarNotificationTrigger)?.dateComponents
    }

    @MainActor
    func testDailyReminderFollowsAuthorization() throws {
        let defaults = try freshPreferences()
        defaults.set(true, forKey: "dailyReminderEnabled")
        defaults.set(7, forKey: "reminderHour")
        let center = FakeCenter()
        let manager = NotificationManager(defaults: defaults, center: center)

        manager.updateAuthorizationStatus(.authorized)
        XCTAssertEqual(pendingDailyTrigger(center)?.hour, 7)
        manager.updateAuthorizationStatus(.denied)
        XCTAssertNil(center.pending["daily_reminder"])
        manager.updateAuthorizationStatus(.authorized)
        XCTAssertNotNil(center.pending["daily_reminder"])
        manager.dailyReminderEnabled = false
        XCTAssertNil(center.pending["daily_reminder"])
    }

    @MainActor
    func testUnknownPermissionKeepsThePendingDailyReminder() throws {
        let defaults = try freshPreferences()
        defaults.set(true, forKey: PrefKey.dailyReminderEnabled)
        let center = FakeCenter()
        center.add(UNNotificationRequest(identifier: "daily_reminder", content: UNMutableNotificationContent(), trigger: nil), withCompletionHandler: nil)
        let manager = NotificationManager(defaults: defaults, center: center)

        manager.reminderHour = 11
        XCTAssertNotNil(center.pending["daily_reminder"])
        manager.updateAuthorizationStatus(.authorized)
        XCTAssertEqual(pendingDailyTrigger(center)?.hour, 11)
    }

    @MainActor
    func testCancelAllResetsPreferencesAndLeavesNothingPending() throws {
        let defaults = try freshPreferences()
        let center = FakeCenter()
        let manager = NotificationManager(defaults: defaults, center: center)
        manager.updateAuthorizationStatus(.authorized)
        manager.syncStreakReminder(streak: 3, lastActiveDate: Date())
        manager.dailyReminderEnabled = true
        manager.taskDueAlertsEnabled = true
        manager.householdActivityEnabled = true
        manager.streakReminderEnabled = false
        manager.reminderHour = 7
        manager.reminderMinute = 15
        manager.streakReminderHour = 20
        manager.streakReminderMinute = 45

        manager.cancelAll()
        // The next setup finishes onboarding before the next launch.
        defaults.set(true, forKey: PrefKey.hasCompletedOnboarding)
        let relaunched = NotificationManager(defaults: defaults, center: center)

        XCTAssertTrue(center.pending.isEmpty)
        for state in [manager, relaunched] {
            XCTAssertFalse(state.dailyReminderEnabled)
            XCTAssertFalse(state.taskDueAlertsEnabled)
            XCTAssertFalse(state.householdActivityEnabled)
            XCTAssertTrue(state.streakReminderEnabled)
            XCTAssertEqual([state.reminderHour, state.reminderMinute], [9, 0])
            XCTAssertEqual([state.streakReminderHour, state.streakReminderMinute], [18, 0])
        }
        for key in ["dailyReminderEnabled", "householdActivityEnabled", "reminderHour", "reminderMinute",
                    "streakReminderEnabled", "streakReminderHour", "streakReminderMinute"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }

        // The erased streak is forgotten too, and an equal new one is planned.
        manager.streakReminderHour = 23
        XCTAssertTrue(center.pending.isEmpty)
        manager.syncStreakReminder(streak: 3, lastActiveDate: Date())
        XCTAssertNotNil(center.pending["streak_reminder"])
    }

    @MainActor
    func testHouseholdActivityNeedsKnownAuthorizationAndOptIn() throws {
        let defaults = try freshPreferences()
        let center = FakeCenter()
        let manager = NotificationManager(defaults: defaults, center: center)
        let activity = HouseholdActivity(
            profileId: UUID(), profileName: "Alex", avatarState: AvatarState(),
            event: .completedTask(name: "Dishes", xp: 10), timestamp: Date()
        )

        // Permission unknown at launch: the one-shot alert would be lost.
        manager.householdActivityEnabled = true
        manager.notifyHouseholdActivity(activity)
        XCTAssertTrue(center.pending.isEmpty)

        manager.updateAuthorizationStatus(.authorized)
        manager.householdActivityEnabled = false
        manager.notifyHouseholdActivity(activity)
        XCTAssertTrue(center.pending.isEmpty)

        manager.householdActivityEnabled = true
        manager.notifyHouseholdActivity(activity)
        let request = try XCTUnwrap(center.pending["household_\(activity.id.uuidString)"])
        XCTAssertNil(request.trigger)
    }

    // MARK: - Delivery

    func testForegroundNotificationsShowABannerListEntryAndSound() {
        XCTAssertEqual(NotificationPresenter.presentationOptions, [.banner, .list, .sound])
        XCTAssertTrue(NotificationPresenter.shared.responds(to: #selector(
            UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:)
        )))
    }

    @MainActor
    func testRemoteChangeWaitsForThePull() async {
        var finished = false
        let result = await RemoteCloudKitChange.deliver(to: {
            try? await Task.sleep(for: .milliseconds(20))
            finished = true
            return .newData
        })
        XCTAssertTrue(finished)
        XCTAssertEqual(result, .newData)
    }

    @MainActor
    func testRemoteChangeGivesUpOnAPullThatOutlastsTheBudget() async {
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        let result = await RemoteCloudKitChange.deliver(to: {
            for await _ in gate {}
            return .newData
        }, timeout: .milliseconds(20))
        release.finish()
        XCTAssertEqual(result, .failed)
    }

    @MainActor
    func testRemoteChangeWithoutAHandlerHasNoData() async {
        let result = await RemoteCloudKitChange.deliver(to: nil)
        XCTAssertEqual(result, .noData)
    }
}
