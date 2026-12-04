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
        calendar: Calendar
    ) -> [String] {
        var earned: [String] = []
        func check(_ id: String, _ condition: Bool) {
            if condition, !profile.unlockedAchievements.contains(id), !earned.contains(id) { earned.append(id) }
        }
        let count = profile.totalTasksCompleted
        check("first_task", count >= 1)
        check("ten_tasks", count >= 10)
        check("fifty_tasks", count >= 50)
        check("hundred_tasks", count >= 100)
        for days in streakMilestones { check("streak_\(days)", profile.currentStreak >= days) }
        for level in [5, 10, 25] { check("level_\(level)", profile.level >= level) }
        check("xp_1000", profile.totalXP >= 1000)
        check("xp_10000", profile.totalXP >= 10000)
        check("five_in_day", ownCompletions.filter { calendar.isDate($0.completedAt, inSameDayAs: now) }.count >= 5)
        check("early_bird", timing == .early)
        check("room_sweep", sweptRoom(of: completedTask, timing: timing, tasks: tasks, ownCompletions: ownCompletions, now: now, calendar: calendar))
        return earned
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
