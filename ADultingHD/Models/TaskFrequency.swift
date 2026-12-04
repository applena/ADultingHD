import Foundation

// MARK: - Task Frequency

/// Raw values are stored in tasks.json and CloudKit: never change them.
/// UI text comes from `displayName`.
enum TaskFrequency: String, Codable, CaseIterable, Identifiable {
    case unscheduled = "No Schedule"
    case daily = "Daily"
    case twiceWeekly = "Twice Weekly"
    case weekly = "Weekly"
    case biweekly = "Biweekly"
    case monthly = "Monthly"
    case quarterly = "Quarterly"
    case semiannually = "Semi-Annually"
    case yearly = "Yearly"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .unscheduled: "No Schedule"
        case .daily: "Daily"
        case .twiceWeekly: "Twice Weekly"
        case .weekly: "Weekly"
        case .biweekly: "Biweekly"
        case .monthly: "Monthly"
        case .quarterly: "Quarterly"
        case .semiannually: "Semi-Annually"
        case .yearly: "Yearly"
        }
    }

    var days: Int {
        switch self {
        case .unscheduled: 0
        case .daily: 1
        case .twiceWeekly: 3
        case .weekly: 7
        case .biweekly: 14
        case .monthly: 30
        case .quarterly: 90
        case .semiannually: 182
        case .yearly: 365
        }
    }

    var icon: String {
        switch self {
        case .unscheduled: "calendar.badge.minus"
        case .daily: "clock"
        case .twiceWeekly: "clock.badge.checkmark"
        case .weekly: "calendar.badge.clock"
        case .biweekly: "calendar"
        case .monthly: "calendar.circle"
        case .quarterly: "calendar.badge.plus"
        case .semiannually: "calendar.badge.exclamationmark"
        case .yearly: "star.circle"
        }
    }

    /// How many specific weekdays this frequency expects (0 for frequencies
    /// that schedule by day-of-month instead).
    var weekdayCount: Int {
        switch self {
        case .weekly, .biweekly: return 1
        case .twiceWeekly: return 2
        default: return 0
        }
    }

    var usesDayOfMonth: Bool {
        switch self {
        case .monthly, .quarterly, .semiannually, .yearly: return true
        default: return false
        }
    }

    /// Safe first-run choices for schedules that need a concrete weekday.
    /// A weekly task without a weekday falls back to interval semantics and
    /// appears immediately, which makes the Home screen look as if it ignores
    /// the user's schedule. Used for catalog and imported tasks; the task
    /// form instead starts from today (`ScheduleSelection.defaultWeekdays`)
    /// because a person adding a task usually means "starting now".
    var defaultWeekdays: [Int] {
        switch self {
        case .twiceWeekly: [2, 5] // Monday and Thursday
        case .weekly, .biweekly: [2] // Monday
        default: []
        }
    }

    /// Days after a completion before `Recurrence` starts searching for the
    /// next weekday/day-of-month match.
    ///
    /// For weekly, monthly, and yearly schedules (anchored to a weekday, a
    /// day of the month, or a day + month) this is about half the cycle, so a
    /// completion resolves to the nearest upcoming slot: an on-time or early
    /// completion skips the slot it just covered, and a late completion (up
    /// to about half a cycle) still lands on the next slot instead of
    /// skipping a whole cycle. Biweekly has a weekday but no week parity, so
    /// its window is half a week: late by up to 4 days or early by up to 2.
    ///
    /// Quarterly and semiannual schedules are anchored only to a day of the
    /// month, so their cycle follows the completion; their gap is one month
    /// short of the cycle so an on-time or early completion lands on the
    /// slot one full cycle later.
    var minGap: Int {
        switch self {
        case .unscheduled: return 0
        case .daily: return 1
        case .twiceWeekly: return 2
        case .weekly: return 4
        case .biweekly: return 10
        case .monthly: return 15
        case .quarterly: return 83
        case .semiannually: return 175
        case .yearly: return 182
        }
    }
}
