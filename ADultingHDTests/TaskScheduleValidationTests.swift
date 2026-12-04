import XCTest
@testable import ADultingHD

final class TaskScheduleValidationTests: XCTestCase {
    func testTwiceWeeklyRequiresTwoDistinctValidDays() {
        XCTAssertFalse(isValid(.twiceWeekly, weekdays: []))
        XCTAssertFalse(isValid(.twiceWeekly, weekdays: [2]))
        XCTAssertTrue(isValid(.twiceWeekly, weekdays: [2, 5]))
        XCTAssertFalse(isValid(.twiceWeekly, weekdays: [2, 5, 7]))
        XCTAssertFalse(isValid(.twiceWeekly, weekdays: [0, 5]))
        XCTAssertFalse(isValid(.twiceWeekly, weekdays: [2, 8]))
    }

    func testWeeklyAndBiweeklyRequireOneDay() {
        for frequency in [TaskFrequency.weekly, .biweekly] {
            XCTAssertFalse(isValid(frequency, weekdays: []))
            XCTAssertTrue(isValid(frequency, weekdays: [1]))
            XCTAssertTrue(isValid(frequency, weekdays: [7]))
            XCTAssertFalse(isValid(frequency, weekdays: [2, 5]))
        }
    }

    func testMonthlySchedulesAcceptOnlySupportedMonthDays() {
        for frequency in [TaskFrequency.monthly, .quarterly, .semiannually, .yearly] {
            XCTAssertFalse(isValid(frequency, dayOfMonth: 0))
            XCTAssertTrue(isValid(frequency, dayOfMonth: 1))
            XCTAssertTrue(isValid(frequency, dayOfMonth: 28))
            XCTAssertFalse(isValid(frequency, dayOfMonth: 29))
        }
    }

    func testOnlyYearlyScheduleValidatesMonth() {
        XCTAssertFalse(isValid(.yearly, month: 0))
        XCTAssertTrue(isValid(.yearly, month: 1))
        XCTAssertTrue(isValid(.yearly, month: 12))
        XCTAssertFalse(isValid(.yearly, month: 13))
        XCTAssertTrue(isValid(.monthly, month: 0))
        XCTAssertTrue(isValid(.daily, weekdays: [], dayOfMonth: 0, month: 0))
        XCTAssertTrue(isValid(.unscheduled, weekdays: [], dayOfMonth: 0, month: 0))
    }

    private func isValid(
        _ frequency: TaskFrequency,
        weekdays: Set<Int> = [],
        dayOfMonth: Int = 1,
        month: Int = 1
    ) -> Bool {
        TaskScheduleValidation.isValid(
            frequency: frequency,
            weekdays: weekdays,
            dayOfMonth: dayOfMonth,
            month: month
        )
    }
}

final class ScheduleSelectionTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // Wednesday, 2026-12-02, noon UTC.
    private var wednesday: Date { utc.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 12))! }

    func testNewWeeklyScheduleDefaultsToToday() {
        var selection = ScheduleSelection(task: nil, now: wednesday, calendar: utc)
        selection.frequency = .weekly
        selection.applyDefaults(now: wednesday, calendar: utc)
        XCTAssertEqual(selection.weekdays, [Weekday.wednesday.rawValue])

        selection.frequency = .twiceWeekly
        selection.applyDefaults(now: wednesday, calendar: utc)
        XCTAssertEqual(selection.weekdays, [Weekday.wednesday.rawValue, Weekday.saturday.rawValue])

        selection.frequency = .monthly
        selection.applyDefaults(now: wednesday, calendar: utc)
        XCTAssertEqual(selection.dayOfMonth, 2)
    }

    func testApplyingScheduleClearsFieldsTheFrequencyDoesNotUse() {
        var task = HouseholdTask(
            id: UUID(), name: "Mop", description: "", category: .general, frequency: .weekly,
            estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        task.scheduledWeekdays = [2]
        var selection = ScheduleSelection(task: task, now: wednesday, calendar: utc)
        selection.frequency = .yearly
        selection.applyDefaults(now: wednesday, calendar: utc)

        let updated = task.applyingSchedule(selection, calendar: utc)

        XCTAssertEqual(updated.frequency, .yearly)
        XCTAssertEqual(updated.scheduledWeekdays, [])
        XCTAssertEqual(updated.scheduledDayOfMonth, 2)
        XCTAssertEqual(updated.scheduledMonth, 12)
    }

    func testOneTimeDueDateOnlyAppliesToNoScheduleTasks() {
        let task = HouseholdTask(
            id: UUID(), name: "Call", description: "", category: .general, frequency: .unscheduled,
            estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        var selection = ScheduleSelection(task: task, now: wednesday, calendar: utc)
        XCTAssertEqual(selection, ScheduleSelection(task: task, now: wednesday, calendar: utc))
        selection.hasOneTimeDueDate = true
        selection.oneTimeDueDate = wednesday

        XCTAssertEqual(task.applyingSchedule(selection, calendar: utc).scheduledOverrideDate, utc.startOfDay(for: wednesday))
    }
}

final class ActivityHeatmapTests: XCTestCase {
    func testRowsFollowTheCalendarsFirstWeekday() {
        for firstWeekday in [1, 2] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            calendar.locale = Locale(identifier: "en_US_POSIX")
            calendar.firstWeekday = firstWeekday
            // Every day of one week, so the label is checked on each weekday.
            for day in 1...7 {
                let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: 12))!
                let weeks = ActivityHeatmap.weeks(endingOn: now, calendar: calendar)
                XCTAssertEqual(weeks.count, 12)
                for week in weeks {
                    for (row, date) in week.enumerated() {
                        guard let date else { continue }
                        let weekday = calendar.component(.weekday, from: date)
                        XCTAssertEqual((weekday - firstWeekday + 7) % 7, row)
                    }
                }
                XCTAssertEqual(weeks.last?.compactMap { $0 }.last, calendar.startOfDay(for: now))
            }
            let labels = ActivityHeatmap.weekdayLabels(calendar: calendar)
            XCTAssertEqual(labels.first, calendar.veryShortWeekdaySymbols[firstWeekday - 1])
        }
    }
}
