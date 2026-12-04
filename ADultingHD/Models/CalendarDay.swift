import Foundation

enum CalendarDay {
    private static func formatter(_ calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    static func string(for date: Date, calendar: Calendar = .current) -> String {
        formatter(calendar).string(from: date)
    }

    /// Noon of that day in `calendar`, so small zone shifts stay on the same day.
    static func date(from string: String, calendar: Calendar = .current) -> Date? {
        formatter(calendar).date(from: string).map { normalized($0, calendar: calendar) }
    }

    static func normalized(_ date: Date, calendar: Calendar = .current) -> Date {
        calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
    }
}

/// Assignment filters for the household task list.
enum AssigneeFilter: Hashable {
    case all
    case mine
    case unassigned
    case member(UUID)
}
