import Foundation

/// The reward rules for one completion: XP, consistency bonuses, and
/// achievements. Pure: every input, including `now` and the calendar, is
/// passed in, and `DataStore` applies the result.
enum RewardEngine {
    static let dailyClearBonusXP = 25
    static let weeklyConsistencyBonusXP = 75
    static let monthlyConsistencyBonusXP = 150
    /// What a completion earns when the task was already done for its
    /// current cycle: doing it again is fine, but it isn't worth full XP.
    static let repeatCompletionXP = 5
    /// Streak lengths that unlock an achievement and get a celebration.
    static let streakMilestones = [3, 7, 14, 30, 100]

    enum Timing: Equatable {
        /// Due today or overdue, or a task with no schedule.
        case due
        /// Done before its scheduled day, the first time this cycle.
        case early
        /// Already done this cycle and not due again yet.
        case repeated
    }

    /// Everything one completion changes.
    struct Completion {
        let record: TaskCompletion
        /// The task with its new `lastCompleted` and any reschedule cleared.
        let task: HouseholdTask
        /// The profile after XP, coins, count, streak, and achievements.
        let profile: UserProfile
        let newAchievements: [String]
    }

    /// Completes `task` for `profile` at `now`.
    /// - Parameters:
    ///   - profile: the profile with its streak current as of `now`.
    ///   - tasks: the household's tasks, `task` among them.
    ///   - householdCompletions: every member's completions in the household.
    ///   - ownCompletions: this user's earlier completions.
    ///   - allowedAchievementIDs: the achievements this player can unlock;
    ///     nil means all of them.
    static func complete(
        _ task: HouseholdTask,
        notes: String?,
        profile: UserProfile,
        householdID: UUID,
        tasks: [HouseholdTask],
        householdCompletions: [TaskCompletion],
        ownCompletions: [TaskCompletion],
        now: Date,
        calendar: Calendar,
        allowedAchievementIDs: Set<String>? = nil
    ) -> Completion {
        let timing = timing(of: task, at: now, calendar: calendar)
        let completedTaskWasScheduled = task.nextOccurrence(calendar: calendar) != nil
        let (xpEarned, streakBonus) = completionXP(for: task, timing: timing, streak: profile.currentStreak)

        var completion = TaskCompletion(
            id: UUID(),
            taskId: task.id,
            taskName: task.name,
            completedAt: now,
            xpEarned: xpEarned,
            streakBonus: streakBonus,
            notes: notes,
            // Attribution always follows whoever actually completed the task
            // on this device, not `task.defaultAssigneeId` — a housemate
            // finishing someone else's assigned chore is credited to
            // themselves.
            profileId: profile.id,
            householdId: householdID,
            // Any one-time date or reschedule this completion clears, so undo
            // can put the task back where it was.
            oneTimeDueDate: task.scheduledOverrideDate,
            isPersonal: task.isPersonal
        )

        // A completion resolves any manual reschedule — the next occurrence
        // goes back to being computed from the recurring schedule, anchored
        // to this completion, like any other task.
        var completedTask = task
        completedTask.lastCompleted = now
        completedTask.scheduledOverrideDate = nil
        let tasksAfter = tasks.map { $0.id == task.id ? completedTask : $0 }

        // Recorded on the completion itself (not just added to
        // `profile.totalXP`) so undo reverses exactly this bonus, and so the
        // same period is never paid twice — see `alreadyAwarded`.
        let bonuses = periodBonuses(
            timing: timing,
            completedTaskWasScheduled: completedTaskWasScheduled,
            tasks: tasksAfter,
            householdCompletions: householdCompletions + [completion],
            ownCompletions: ownCompletions,
            now: now,
            calendar: calendar
        )
        if bonuses.values.reduce(0, +) > 0 { completion.periodBonuses = bonuses }

        var profile = profile
        profile.totalXP += completion.totalXP + completion.periodBonusTotal
        profile.coins += completion.totalXP
        profile.totalTasksCompleted += 1
        let ownAfter = ownCompletions + [completion]
        let streak = Recurrence.computeStreak(
            from: ownAfter, retainedDays: profile.retainedActiveDays, asOf: now, calendar: calendar
        )
        profile.currentStreak = streak.currentStreak
        profile.longestStreak = streak.longestStreak
        profile.lastActiveDate = streak.lastActiveDate

        let achievements = newAchievements(
            profile: profile,
            ownCompletions: ownAfter,
            completedTask: task,
            timing: timing,
            tasks: tasksAfter,
            now: now,
            calendar: calendar,
            allowedAchievementIDs: allowedAchievementIDs
        )
        profile.unlockedAchievements.append(contentsOf: achievements)
        return Completion(record: completion, task: completedTask, profile: profile, newAchievements: achievements)
    }

    /// When this completion happens relative to `task`'s schedule. `task` is
    /// the task as it was before the completion.
    ///
    /// Not due, and already completed: it is a repeat when completing it
    /// now would not move its next occurrence (the current one was already
    /// satisfied), or always for an interval task (no fixed day), whose
    /// next occurrence is simply counted from the last completion.
    static func timing(of task: HouseholdTask, at now: Date, calendar: Calendar) -> Timing {
        guard let next = task.nextOccurrence(calendar: calendar) else {
            // No schedule: the first completion of a one-time task counts in
            // full; repeating a finished one does not.
            return task.isDoneOneTime ? .repeated : .due
        }
        if Recurrence.isDue(occurrence: next, on: now, calendar: calendar) { return .due }
        guard task.lastCompleted != nil, task.frequency != .unscheduled else { return .early }
        guard task.hasFixedScheduleDay else { return .repeated }
        var completedNow = task
        completedNow.lastCompleted = now
        completedNow.scheduledOverrideDate = nil
        return completedNow.nextOccurrence(calendar: calendar) == next ? .repeated : .early
    }

    /// XP and streak bonus for completing `task` with `timing`.
    static func completionXP(for task: HouseholdTask, timing: Timing, streak: Int) -> (xp: Int, streakBonus: Int) {
        timing == .repeated
            ? (repeatCompletionXP, 0)
            : (task.xpReward, UserProfile.streakBonusXP(for: streak))
    }

    /// Period bonuses this completion earns, keyed "daily", "weekly",
    /// "monthly".
    /// - Parameters:
    ///   - tasks: the household's tasks after this completion.
    ///   - householdCompletions: every member's completions in the household,
    ///     including this one. A household task counts as done whoever did it.
    ///   - ownCompletions: this user's earlier completions. A period already
    ///     paid on one of them is not paid again, on any device.
    static func periodBonuses(
        timing: Timing,
        completedTaskWasScheduled: Bool,
        tasks: [HouseholdTask],
        householdCompletions: [TaskCompletion],
        ownCompletions: [TaskCompletion],
        now: Date,
        calendar: Calendar
    ) -> [String: Int] {
        guard timing != .repeated else { return [:] }
        var bonuses: [String: Int] = [:]
        func award(_ period: String, _ interval: DateInterval?, xp: Int) {
            guard let interval, !alreadyAwarded(period, in: interval, ownCompletions: ownCompletions) else { return }
            bonuses[period] = xp
        }

        let today = calendar.dateInterval(of: .day, for: now)
        if completedTaskWasScheduled, !tasks.contains(where: { $0.isDue(on: now, calendar: calendar) }) {
            award("daily", today, xp: dailyClearBonusXP)
        }
        let windows = [("weekly", calendar.weekInterval(containing: now), weeklyConsistencyBonusXP),
                       ("monthly", calendar.dateInterval(of: .month, for: now), monthlyConsistencyBonusXP)]
        for (period, window, xp) in windows {
            guard let window,
                  isConsistent(in: window, tasks: tasks, completions: householdCompletions, calendar: calendar)
            else { continue }
            award(period, window, xp: xp)
        }
        return bonuses
    }

    /// Every recurring task with an occurrence due by the end of `window`
    /// was done inside it, and at least one was. A semiannual task that
    /// isn't due doesn't block the weekly bonus.
    static func isConsistent(
        in window: DateInterval,
        tasks: [HouseholdTask],
        completions: [TaskCompletion],
        calendar: Calendar
    ) -> Bool {
        let doneInWindow = Set(completions.filter { window.contains($0.completedAt) }.map(\.taskId))
        var anyDone = false
        for task in tasks where task.isActive && task.frequency != .unscheduled {
            if doneInWindow.contains(task.id) {
                anyDone = true
            } else if let next = task.nextOccurrence(calendar: calendar), next < window.end {
                return false
            }
        }
        return anyDone
    }

    static func alreadyAwarded(_ period: String, in window: DateInterval, ownCompletions: [TaskCompletion]) -> Bool {
        ownCompletions.contains { window.contains($0.completedAt) && $0.periodBonuses?[period] != nil }
    }

    /// Achievement ids this completion newly unlocks.
    /// - Parameters:
    ///   - profile: the profile after the completion's XP, count, and streak.
    ///   - ownCompletions: this user's completions, including this one.
    ///   - completedTask: the task as it was before the completion.
    ///   - tasks: the household's tasks after this completion.
    static func newAchievements(
        profile: UserProfile,
        ownCompletions: [TaskCompletion],
        completedTask: HouseholdTask,
        timing: Timing,
        tasks: [HouseholdTask],
        now: Date,
        calendar: Calendar,
        allowedAchievementIDs: Set<String>? = nil
    ) -> [String] {
        var met = cumulativeAchievements(profile: profile, streak: profile.currentStreak)
        func check(_ id: String, _ condition: Bool) {
            if condition { met.append(id) }
        }
        check("five_in_day", ownCompletions.filter { calendar.isDate($0.completedAt, inSameDayAs: now) }.count >= 5)
        check("early_bird", timing == .early)
        check("room_sweep", sweptRoom(of: completedTask, timing: timing, tasks: tasks, ownCompletions: ownCompletions, now: now, calendar: calendar))
        return met.filter {
            !profile.unlockedAchievements.contains($0) && (allowedAchievementIDs?.contains($0) ?? true)
        }
    }

    /// Achievements the profile's totals already satisfy but that are still
    /// locked, as after upgrading to Pro. Streaks count the best one ever.
    /// Achievements tied to a single moment (such as Room Sweep) can't be
    /// recovered from totals.
    static func retroactiveAchievements(profile: UserProfile) -> [String] {
        cumulativeAchievements(profile: profile, streak: max(profile.currentStreak, profile.longestStreak))
            .filter { !profile.unlockedAchievements.contains($0) }
    }

    /// Task-count, streak, level, and XP achievements that are satisfied.
    private static func cumulativeAchievements(profile: UserProfile, streak: Int) -> [String] {
        var met: [String] = []
        func check(_ id: String, _ condition: Bool) {
            if condition { met.append(id) }
        }
        let count = profile.totalTasksCompleted
        check("first_task", count >= 1)
        check("ten_tasks", count >= 10)
        check("fifty_tasks", count >= 50)
        check("hundred_tasks", count >= 100)
        for days in streakMilestones { check("streak_\(days)", streak >= days) }
        for level in [5, 10, 25] { check("level_\(level)", profile.level >= level) }
        check("xp_1000", profile.totalXP >= 1000)
        check("xp_10000", profile.totalXP >= 10000)
        return met
    }

    /// This completion finished the last due task in its room, and the user
    /// did at least two of that room's tasks today.
    static func sweptRoom(
        of completedTask: HouseholdTask,
        timing: Timing,
        tasks: [HouseholdTask],
        ownCompletions: [TaskCompletion],
        now: Date,
        calendar: Calendar
    ) -> Bool {
        guard timing == .due, let room = HouseholdTask.roomIdentity(completedTask.room) else { return false }
        let roomTasks = tasks.filter { $0.isActive && HouseholdTask.roomIdentity($0.room) == room }
        guard !roomTasks.contains(where: { $0.isDue(on: now, calendar: calendar) }) else { return false }
        let roomTaskIDs = Set(roomTasks.map(\.id))
        let doneToday = Set(ownCompletions
            .filter { roomTaskIDs.contains($0.taskId) && calendar.isDate($0.completedAt, inSameDayAs: now) }
            .map(\.taskId))
        return doneToday.count >= 2
    }
}
