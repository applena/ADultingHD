import Foundation
import UserNotifications
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "Notifications")

/// The slice of `UNUserNotificationCenter` that scheduling needs, so tests
/// can record requests instead of scheduling real ones.
protocol NotificationScheduling: Sendable {
    func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?)
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeAllPendingNotificationRequests()
    func pendingNotificationRequests() async -> [UNNotificationRequest]
}

extension UNUserNotificationCenter: NotificationScheduling {}

@MainActor
@Observable
final class NotificationManager {
    /// Re-plans the streak warning whenever authorization actually flips —
    /// covers both cold launch (`checkAuthorizationStatus()` resolves after
    /// `DataStore.load()` already synced while this was stale-false) and
    /// the user granting permission from Settings mid-session.
    /// The full system status, so "denied" (iOS won't ask again) can be told
    /// apart from "not asked yet". Nil until the first check so startup
    /// doesn't remove valid task alerts before permission is known.
    private(set) var authorizationStatus: UNAuthorizationStatus? {
        didSet {
            if oldValue != authorizationStatus {
                reconcileDailyReminder()
                reconcileTaskReminders()
            }
            guard isAuthorized != Self.isAuthorized(oldValue) else { return }
            rescheduleStreakReminderFromSnapshot()
        }
    }
    var isAuthorized: Bool { Self.isAuthorized(authorizationStatus) }
    var isDenied: Bool { authorizationStatus == .denied }

    /// Per-task "X is due!" alerts. Off by default so a new install gets at
    /// most one scheduled notification a day; installs from before this
    /// setting existed keep receiving them (decided once, on first launch of
    /// this version).
    var taskDueAlertsEnabled: Bool {
        didSet {
            guard taskDueAlertsEnabled != oldValue else { return }
            defaults.set(taskDueAlertsEnabled, forKey: PrefKey.taskDueAlertsEnabled)
            reconcileTaskReminders()
        }
    }
    /// A nil result means the workspace hasn't loaded yet, not an empty home.
    @ObservationIgnored var reminderTasks: (() -> [HouseholdTask]?)?
    @ObservationIgnored private var taskReminderSync: Task<Void, Never>?

    static func initialTaskDueAlertsEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard !LaunchArgument.usesFixture else { return false }
        if let stored = defaults.object(forKey: PrefKey.taskDueAlertsEnabled) as? Bool { return stored }
        let isExistingInstall = defaults.bool(forKey: PrefKey.hasCompletedOnboarding)
        defaults.set(isExistingInstall, forKey: PrefKey.taskDueAlertsEnabled)
        return isExistingInstall
    }

    /// Reminder Time drives both the daily reminder and per-task alerts.
    var reminderTimeIsUsed: Bool { dailyReminderEnabled || taskDueAlertsEnabled }
    var householdActivityEnabled: Bool {
        didSet { defaults.set(householdActivityEnabled, forKey: PrefKey.householdActivityEnabled) }
    }
    var dailyReminderEnabled: Bool {
        didSet {
            defaults.set(dailyReminderEnabled, forKey: PrefKey.dailyReminderEnabled)
            reconcileDailyReminder()
        }
    }
    var reminderHour: Int {
        didSet {
            guard reminderHour != oldValue else { return }
            defaults.set(reminderHour, forKey: PrefKey.reminderHour)
            reconcileDailyReminder()
            if taskDueAlertsEnabled { reconcileTaskReminders() }
        }
    }
    var reminderMinute: Int {
        didSet {
            guard reminderMinute != oldValue else { return }
            defaults.set(reminderMinute, forKey: PrefKey.reminderMinute)
            reconcileDailyReminder()
            if taskDueAlertsEnabled { reconcileTaskReminders() }
        }
    }
    /// Streak protection defaults ON (unlike the opt-in daily reminder):
    /// anyone who authorized notifications for a streak game expects to be
    /// warned before losing the streak. It only ever fires while a live
    /// streak is one missed day from dying — see
    /// `Recurrence.streakReminderFireDate`.
    var streakReminderEnabled: Bool {
        didSet {
            defaults.set(streakReminderEnabled, forKey: PrefKey.streakReminderEnabled)
            rescheduleStreakReminderFromSnapshot()
        }
    }
    var streakReminderHour: Int {
        didSet {
            guard streakReminderHour != oldValue else { return }
            defaults.set(streakReminderHour, forKey: PrefKey.streakReminderHour)
            rescheduleStreakReminderFromSnapshot()
        }
    }
    var streakReminderMinute: Int {
        didSet {
            guard streakReminderMinute != oldValue else { return }
            defaults.set(streakReminderMinute, forKey: PrefKey.streakReminderMinute)
            rescheduleStreakReminderFromSnapshot()
        }
    }

    /// Last streak state handed to `syncStreakReminder` — kept so the
    /// Settings toggles/time picker and the `isAuthorized` flip can re-plan
    /// the pending warning without a back-reference to `DataStore`.
    private(set) var streakSnapshot: (streak: Int, lastActiveDate: Date?) = (0, nil)

    /// The (streak, fireDate) pair last applied to the notification center
    /// (`fireDate == nil` means "nothing pending"). Re-syncs that compute
    /// an identical plan — the dominant case: every iCloud-triggered
    /// reload, every completion's pre-insert streak refresh — early-return
    /// on this compare instead of paying notification-center round-trips.
    private(set) var appliedStreakPlan: (streak: Int, fireDate: Date?)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let center: any NotificationScheduling

    private enum Default {
        static let reminderHour = 9
        static let reminderMinute = 0
        static let streakReminderEnabled = true
        static let streakReminderHour = 18
        static let streakReminderMinute = 0
    }

    init(defaults: UserDefaults = .standard, center: any NotificationScheduling = UNUserNotificationCenter.current()) {
        self.defaults = defaults
        self.center = center
        taskDueAlertsEnabled = Self.initialTaskDueAlertsEnabled(defaults: defaults)
        householdActivityEnabled = defaults.bool(forKey: PrefKey.householdActivityEnabled)
        dailyReminderEnabled = defaults.bool(forKey: PrefKey.dailyReminderEnabled)
        reminderHour = defaults.object(forKey: PrefKey.reminderHour) as? Int ?? Default.reminderHour
        reminderMinute = defaults.object(forKey: PrefKey.reminderMinute) as? Int ?? Default.reminderMinute
        streakReminderEnabled = defaults.object(forKey: PrefKey.streakReminderEnabled) as? Bool ?? Default.streakReminderEnabled
        streakReminderHour = defaults.object(forKey: PrefKey.streakReminderHour) as? Int ?? Default.streakReminderHour
        streakReminderMinute = defaults.object(forKey: PrefKey.streakReminderMinute) as? Int ?? Default.streakReminderMinute
    }

    func requestAuthorization() async {
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        } catch {
            logger.error("Notification auth error: \(error.localizedDescription)")
        }
        await checkAuthorizationStatus()
        logger.info("Notification authorization: \(self.isAuthorized)")
    }

    func checkAuthorizationStatus() async {
        guard !ProcessInfo.processInfo.isRunningUnitTests else { return }
        updateAuthorizationStatus(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    func updateAuthorizationStatus(_ status: UNAuthorizationStatus) {
        authorizationStatus = status
    }

    private static func isAuthorized(_ status: UNAuthorizationStatus?) -> Bool {
        switch status {
        case .authorized, .provisional: return true
        #if os(iOS)
        case .ephemeral: return true
        #endif
        default: return false
        }
    }

    /// Makes the pending daily reminder match the toggle and permission.
    /// While permission is still unknown, an enabled reminder is left alone.
    private func reconcileDailyReminder() {
        guard !dailyReminderEnabled || authorizationStatus != nil else { return }
        if dailyReminderEnabled && isAuthorized {
            scheduleDailyReminder()
        } else {
            cancelDailyReminder()
        }
    }

    private func scheduleDailyReminder() {
        var components = DateComponents()
        components.hour = reminderHour
        components.minute = reminderMinute
        schedule(
            identifier: "daily_reminder",
            title: "Time to adult!",
            body: "Check your tasks for today and keep your streak alive.",
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
        )
        logger.info("Daily reminder scheduled for \(self.reminderHour):\(String(format: "%02d", self.reminderMinute))")
    }

    private func cancelDailyReminder() {
        center.removePendingNotificationRequests(withIdentifiers: ["daily_reminder"])
    }

    /// Replaces the pending streak-at-risk warning to match the given streak
    /// state. Call whenever the streak may have changed — completion, undo,
    /// (re)load, day rollover. Completing a task moves `lastActiveDate`
    /// forward, which re-plans the warning for the following evening; a dead
    /// or absent streak cancels it (`streakReminderFireDate` returns nil).
    func syncStreakReminder(streak: Int, lastActiveDate: Date?) {
        streakSnapshot = (streak, lastActiveDate)
        rescheduleStreakReminderFromSnapshot()
    }

    private func rescheduleStreakReminderFromSnapshot() {
        let fireDate: Date? = (isAuthorized && streakReminderEnabled)
            ? Recurrence.streakReminderFireDate(
                lastActiveDate: streakSnapshot.lastActiveDate,
                currentStreak: streakSnapshot.streak,
                asOf: Date(),
                hour: streakReminderHour,
                minute: streakReminderMinute
            )
            : nil
        let plan = (streak: streakSnapshot.streak, fireDate: fireDate)
        if let applied = appliedStreakPlan, applied == plan { return }
        appliedStreakPlan = plan

        guard let fireDate else {
            center.removePendingNotificationRequests(withIdentifiers: ["streak_reminder"])
            return
        }

        let streak = streakSnapshot.streak
        schedule(
            identifier: "streak_reminder",
            title: "🔥 Your \(streak)-day streak is on the line!",
            body: "One task before midnight keeps it going — and earns +\(UserProfile.streakBonusXP(for: streak)) bonus XP.",
            trigger: UNCalendarNotificationTrigger(
                dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate),
                repeats: false
            )
        )
    }

    /// Routine edits stay targeted. An outstanding full sync already covers
    /// edits made while it waits for the notification center.
    func scheduleTaskReminder(for task: HouseholdTask) {
        guard taskReminderSync == nil, isAuthorized else { return }
        guard let request = Self.taskRequest(
            for: task, enabled: taskDueAlertsEnabled, hour: reminderHour, minute: reminderMinute
        ) else {
            cancelTaskReminder(for: task)
            return
        }
        add(request)
    }

    private static func taskRequest(for task: HouseholdTask, enabled: Bool, hour: Int, minute: Int) -> UNNotificationRequest? {
        guard let components = taskReminderComponents(
            dueDate: task.dueDate, alertsEnabled: enabled, hour: hour, minute: minute
        ), let fireDate = Calendar.current.date(from: components), fireDate > Date() else { return nil }
        return request(
            identifier: "task_\(task.id.uuidString)",
            title: "\(task.name) is due!",
            body: task.room.map { "\($0) task — \(task.estimatedMinutes) min, +\(task.xpReward) XP" }
                ?? "\(task.estimatedMinutes) min, +\(task.xpReward) XP",
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }

    /// When a task's alert should fire, or `nil` when it should have none:
    /// per-task alerts off, or the task has no upcoming occurrence.
    nonisolated static func taskReminderComponents(dueDate: Date?, alertsEnabled: Bool, hour: Int, minute: Int, calendar: Calendar = .current) -> DateComponents? {
        guard alertsEnabled, let dueDate else { return nil }
        var components = calendar.dateComponents([.year, .month, .day], from: dueDate)
        components.hour = hour
        components.minute = minute
        return components
    }

    func cancelTaskReminder(for task: HouseholdTask) {
        guard taskReminderSync == nil else { return }
        center.removePendingNotificationRequests(withIdentifiers: ["task_\(task.id.uuidString)"])
    }

    /// Enqueue only, so storage transactions never wait on the center. Read
    /// the current home and preferences *after* the single pending lookup.
    /// No suspension between planning and applying can resurrect an old plan.
    func reconcileTaskReminders() {
        guard taskReminderSync == nil, authorizationStatus != nil else { return }
        taskReminderSync = Task {
            let pending = await center.pendingNotificationRequests()
            guard !Task.isCancelled else { return }
            taskReminderSync = nil
            guard let tasks = reminderTasks?() else { return }
            let changes = Self.taskReminderChanges(
                pending: pending, tasks: tasks, authorized: isAuthorized,
                enabled: taskDueAlertsEnabled, hour: reminderHour, minute: reminderMinute
            )
            if !changes.remove.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: changes.remove)
            }
            for request in changes.add { add(request) }
        }
    }

    static func taskReminderChanges(
        pending: [UNNotificationRequest], tasks: [HouseholdTask], authorized: Bool,
        enabled: Bool, hour: Int, minute: Int
    ) -> (remove: [String], add: [UNNotificationRequest]) {
        var existing = [String: UNNotificationRequest]()
        for request in pending where request.identifier.hasPrefix("task_") {
            existing[request.identifier] = request
        }
        var additions = [UNNotificationRequest]()
        if enabled && authorized {
            for task in tasks {
                guard let request = taskRequest(for: task, enabled: enabled, hour: hour, minute: minute) else { continue }
                if let old = existing.removeValue(forKey: request.identifier),
                   old.content.title == request.content.title, old.content.body == request.content.body,
                   let trigger = old.trigger as? UNCalendarNotificationTrigger, !trigger.repeats,
                   trigger.dateComponents == (request.trigger as? UNCalendarNotificationTrigger)?.dateComponents {
                    continue
                }
                additions.append(request)
            }
        }
        return (Array(existing.keys), additions)
    }

    /// Removes every pending notification and returns the preferences to a
    /// fresh install's, so no toggle stays on with nothing scheduled.
    func cancelAll() {
        // Forget the streak first, so the observers can't plan a warning for it.
        syncStreakReminder(streak: 0, lastActiveDate: nil)
        resetPreferences()
        // After the reset, whose observers may enqueue a sync or a request.
        taskReminderSync?.cancel()
        taskReminderSync = nil
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        streakSnapshot = (0, nil)
        appliedStreakPlan = nil
    }

    private func resetPreferences() {
        // Toggles first, so the time observers have nothing to reschedule.
        dailyReminderEnabled = false
        taskDueAlertsEnabled = false
        householdActivityEnabled = false
        reminderHour = Default.reminderHour
        reminderMinute = Default.reminderMinute
        streakReminderEnabled = Default.streakReminderEnabled
        streakReminderHour = Default.streakReminderHour
        streakReminderMinute = Default.streakReminderMinute
        // Last, because the observers above write the keys back. Task alerts
        // keep their stored `false`: an absent value is re-decided from the
        // onboarding flag, which would turn alerts on after the next setup.
        for key in [PrefKey.dailyReminderEnabled, PrefKey.householdActivityEnabled,
                    PrefKey.reminderHour, PrefKey.reminderMinute, PrefKey.streakReminderEnabled,
                    PrefKey.streakReminderHour, PrefKey.streakReminderMinute] {
            defaults.removeObject(forKey: key)
        }
    }

    func notifyHouseholdActivity(_ activity: HouseholdActivity) {
        guard isAuthorized, householdActivityEnabled else { return }
        schedule(
            identifier: "household_\(activity.id.uuidString)",
            title: activity.notificationTitle,
            body: activity.notificationBody,
            trigger: nil
        )
    }

    /// Shared content→request→add path for every notification this manager
    /// schedules. Adding with an identifier that's already pending replaces
    /// it, so callers never need a paired cancel first.
    private func schedule(identifier: String, title: String, body: String, trigger: UNNotificationTrigger?) {
        add(Self.request(identifier: identifier, title: title, body: body, trigger: trigger))
    }

    private static func request(identifier: String, title: String, body: String, trigger: UNNotificationTrigger?) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }

    private func add(_ request: UNNotificationRequest) {
        let identifier = request.identifier
        center.add(request) { error in
            if let error {
                logger.error("Failed to schedule \(identifier): \(error.localizedDescription)")
            }
        }
    }
}
