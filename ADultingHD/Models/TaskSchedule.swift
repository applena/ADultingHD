import Foundation

/// Both schedule editors validate the same selection before saving it.
enum TaskScheduleValidation {
    static func isValid(frequency: TaskFrequency, weekdays: Set<Int>, dayOfMonth: Int, month: Int) -> Bool {
        if frequency.weekdayCount > 0 {
            return weekdays.count == frequency.weekdayCount && weekdays.allSatisfy { (1...7).contains($0) }
        }
        if frequency.usesDayOfMonth && !(1...28).contains(dayOfMonth) { return false }
        return frequency != .yearly || (1...12).contains(month)
    }
}

/// What a schedule editor is holding: the frequency plus whichever day
/// fields it needs. The add/edit form and the detail screen's schedule sheet
/// both edit one of these and save it through `HouseholdTask.applyingSchedule`,
/// so the same input always produces the same task.
struct ScheduleSelection: Equatable {
    var frequency: TaskFrequency
    var weekdays: Set<Int>
    var dayOfMonth: Int
    var month: Int
    var hasOneTimeDueDate: Bool
    var oneTimeDueDate: Date

    /// Starts from `task`'s schedule, or a no-schedule task. Missing day
    /// fields default to today.
    init(task: HouseholdTask?, now: Date = Date(), calendar: Calendar = .current) {
        let frequency = task?.frequency ?? .unscheduled
        self.frequency = frequency
        self.weekdays = Set(task?.scheduledWeekdays ?? [])
        self.dayOfMonth = task?.scheduledDayOfMonth ?? Self.todayDayOfMonth(now, calendar)
        self.month = task?.scheduledMonth ?? calendar.component(.month, from: now)
        self.hasOneTimeDueDate = frequency == .unscheduled && task?.scheduledOverrideDate != nil
        self.oneTimeDueDate = task?.scheduledOverrideDate ?? now
        if weekdays.count != frequency.weekdayCount {
            weekdays = Self.defaultWeekdays(for: frequency, now: now, calendar: calendar)
        }
    }

    var isValid: Bool {
        TaskScheduleValidation.isValid(frequency: frequency, weekdays: weekdays, dayOfMonth: dayOfMonth, month: month)
    }

    /// Call after `frequency` changes: fills in the days it needs, starting
    /// from today rather than a fixed Monday.
    mutating func applyDefaults(now: Date = Date(), calendar: Calendar = .current) {
        if frequency != .unscheduled { hasOneTimeDueDate = false }
        if frequency.weekdayCount > 0, weekdays.count != frequency.weekdayCount {
            weekdays = Self.defaultWeekdays(for: frequency, now: now, calendar: calendar)
        }
        if frequency.usesDayOfMonth, !(1...28).contains(dayOfMonth) {
            dayOfMonth = Self.todayDayOfMonth(now, calendar)
        }
        if frequency == .yearly, !(1...12).contains(month) {
            month = calendar.component(.month, from: now)
        }
    }

    /// Today, plus (for twice weekly) the day three days later.
    static func defaultWeekdays(for frequency: TaskFrequency, now: Date, calendar: Calendar) -> Set<Int> {
        let today = calendar.component(.weekday, from: now)
        switch frequency.weekdayCount {
        case 1: return [today]
        case 2: return [today, (today + 2) % 7 + 1]
        default: return []
        }
    }

    private static func todayDayOfMonth(_ now: Date, _ calendar: Calendar) -> Int {
        min(calendar.component(.day, from: now), 28)
    }
}

extension HouseholdTask {
    /// This task with `selection`'s schedule; fields the frequency doesn't
    /// use are cleared. A one-time date only applies to no-schedule tasks.
    func applyingSchedule(_ selection: ScheduleSelection, calendar: Calendar = .current) -> HouseholdTask {
        var task = self
        task.frequency = selection.frequency
        task.scheduledWeekdays = selection.frequency.weekdayCount > 0 ? selection.weekdays.sorted() : []
        task.scheduledDayOfMonth = selection.frequency.usesDayOfMonth ? selection.dayOfMonth : nil
        task.scheduledMonth = selection.frequency == .yearly ? selection.month : nil
        if selection.frequency == .unscheduled {
            task.scheduledOverrideDate = selection.hasOneTimeDueDate
                ? calendar.startOfDay(for: selection.oneTimeDueDate)
                : nil
        }
        return task
    }
}
