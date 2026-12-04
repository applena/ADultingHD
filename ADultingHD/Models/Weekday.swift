import Foundation

// MARK: - Weekday helpers

/// Apple `Calendar.component(.weekday:)` convention: 1 = Sunday … 7 = Saturday.
enum Weekday: Int, CaseIterable, Identifiable {
    case sunday = 1, monday, tuesday, wednesday, thursday, friday, saturday

    var id: Int { rawValue }

    var shortLabel: String { Calendar.current.shortWeekdaySymbols[rawValue - 1] }

    static func label(for weekdays: [Int]) -> String {
        weekdays.compactMap(Weekday.init(rawValue:))
            .sorted { $0.rawValue < $1.rawValue }
            .map(\.shortLabel)
            .joined(separator: ", ")
    }
}

extension Calendar {
    /// The calendar week (per this calendar's `.weekOfYear` boundary)
    /// containing `date`. The single source of truth for "this week" —
    /// shared by `RewardEngine`'s weekly consistency bonus and
    /// `WeeklyLeaderboard`'s XP aggregation — so both agree on where a week
    /// starts and ends.
    func weekInterval(containing date: Date) -> DateInterval? {
        dateInterval(of: .weekOfYear, for: date)
    }
}

func shortMonthName(_ month: Int) -> String {
    let symbols = Calendar.current.shortMonthSymbols
    guard (1...symbols.count).contains(month) else { return "" }
    return symbols[month - 1]
}
