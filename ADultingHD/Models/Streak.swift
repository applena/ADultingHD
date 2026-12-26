import Foundation

/// Streaks are derived from the completion log, plus the active days kept
/// from removed households; see `computeStreak`.
extension Recurrence {
    /// Days a streak survives past its last active day before dying: a
    /// completion on day D keeps the streak alive through D+1 (the grace
    /// day) and it dies at the following midnight. Shared by
    /// `computeStreak` (survival check) and `streakReminderFireDate`
    /// (which day the at-risk warning belongs on) so the two can't drift.
    private static let streakGraceDays = 1

    struct StreakSummary: Equatable {
        let currentStreak: Int
        let longestStreak: Int
        let lastActiveDate: Date?
    }

    /// Derives streak state from the completion log instead of trusting a
    /// running counter. Completion timestamps are reduced to unique calendar
    /// days, so completing several tasks on one day advances the streak once.
    /// A streak remains current through the day after the last completion —
    /// matching the app's existing end-of-day grace period — and becomes zero
    /// after a missed full day. This is intentionally pure so undo, CloudKit
    /// merges, reloads, and widgets all get the same answer.
    static func computeStreak(
        from completions: [TaskCompletion],
        retainedDays: [Date] = [],
        asOf referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> StreakSummary {
        let referenceDay = calendar.startOfDay(for: referenceDate)
        let activeDays = Set(
            (completions.map(\.completedAt) + retainedDays)
                .map { calendar.startOfDay(for: $0) }
                .filter { $0 <= referenceDay }
        )
        let sortedDays = activeDays.sorted()

        guard let lastActiveDate = sortedDays.last else {
            return StreakSummary(currentStreak: 0, longestStreak: 0, lastActiveDate: nil)
        }

        var longestStreak = 1
        var runningStreak = 1
        for (previousDay, day) in zip(sortedDays, sortedDays.dropFirst()) {
            let gap = calendar.dateComponents([.day], from: previousDay, to: day).day
            if gap == 1 {
                runningStreak += 1
            } else {
                longestStreak = max(longestStreak, runningStreak)
                runningStreak = 1
            }
        }
        longestStreak = max(longestStreak, runningStreak)

        let daysSinceLastActivity = calendar.dateComponents(
            [.day], from: lastActiveDate, to: referenceDay
        ).day ?? Int.max

        var currentStreak = 0
        if (0...streakGraceDays).contains(daysSinceLastActivity) {
            currentStreak = 1
            var cursor = lastActiveDate
            for day in sortedDays.dropLast().reversed() {
                guard let expectedPreviousDay = calendar.date(byAdding: .day, value: -1, to: cursor),
                      day == expectedPreviousDay else { break }
                currentStreak += 1
                cursor = day
            }
        }

        return StreakSummary(
            currentStreak: currentStreak,
            longestStreak: longestStreak,
            lastActiveDate: lastActiveDate
        )
    }

    /// One of `dates` per calendar day, oldest first.
    static func onePerDay(_ dates: [Date], calendar: Calendar = .current) -> [Date] {
        Dictionary(dates.map { (calendar.startOfDay(for: $0), $0) }, uniquingKeysWith: min).values.sorted()
    }

    /// The moment an evening "streak at risk" warning should fire, or `nil`
    /// when there's nothing to warn about. The streak survives through the
    /// day after `lastActiveDate` (see `computeStreak`'s grace period) and
    /// dies at the following midnight — so the one moment a warning has
    /// value is the evening of that grace day, while a single completion
    /// can still save it. Returns `lastActiveDate + 1 day` at
    /// `hour`:`minute`, or `nil` when the streak is already dead (`streak
    /// == 0`), never started (`lastActiveDate == nil`), or the warning
    /// moment has already passed — a trigger date in the past would fire
    /// immediately, pinging the user while they're likely in the app.
    static func streakReminderFireDate(
        lastActiveDate: Date?,
        currentStreak: Int,
        asOf referenceDate: Date,
        hour: Int,
        minute: Int,
        calendar: Calendar = .current
    ) -> Date? {
        guard currentStreak > 0, let lastActiveDate else { return nil }
        let lastActiveDay = calendar.startOfDay(for: lastActiveDate)
        guard let riskDay = calendar.date(byAdding: .day, value: streakGraceDays, to: lastActiveDay),
              let fireDate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: riskDay)
        else { return nil }
        return fireDate > referenceDate ? fireDate : nil
    }
}
