import Foundation

/// Everything the screens derive from the task list's schedules, computed
/// once per change to the tasks or the day instead of on every view access.
/// Pure: `DataStore` rebuilds it and the views read it.
struct DerivedTaskState {
    let day: Date
    let calendar: Calendar
    /// Next occurrence of each scheduled task, paused ones included.
    let occurrences: [UUID: Date]
    /// Active tasks due on or before `day`, longest-missed first.
    let due: [HouseholdTask]
    /// The subset of `due` whose occurrence has passed.
    let overdue: [HouseholdTask]

    /// Tasks that aren't paused, in list order.
    let active: [HouseholdTask]

    init(tasks: [HouseholdTask], day: Date, calendar: Calendar = .current) {
        let day = calendar.startOfDay(for: day)
        self.day = day
        self.calendar = calendar
        active = tasks.filter(\.isActive)
        var occurrences: [UUID: Date] = [:]
        for task in tasks {
            if let occurrence = task.nextOccurrence(calendar: calendar) { occurrences[task.id] = occurrence }
        }
        self.occurrences = occurrences
        let dueWithOccurrence = active
            .compactMap { task -> (task: HouseholdTask, occurrence: Date)? in
                guard let occurrence = occurrences[task.id],
                      Recurrence.isDue(occurrence: occurrence, on: day, calendar: calendar) else { return nil }
                return (task, occurrence)
            }
            .sorted { $0.occurrence < $1.occurrence }
        due = dueWithOccurrence.map(\.task)
        overdue = dueWithOccurrence
            .filter { Recurrence.isOverdue(occurrence: $0.occurrence, on: day, calendar: calendar) }
            .map(\.task)
    }

    /// Due, overdue, and days overdue for `task` as of `day`. `task` is
    /// expected to be current: its cached occurrence is used when it has one.
    /// A task added since this state was built is computed on the spot.
    func status(of task: HouseholdTask) -> (isDue: Bool, isOverdue: Bool, daysOverdue: Int) {
        let occurrence = occurrences[task.id] ?? task.nextOccurrence(calendar: calendar)
        guard let occurrence else { return (false, false, 0) }
        return (
            Recurrence.isDue(occurrence: occurrence, on: day, calendar: calendar),
            Recurrence.isOverdue(occurrence: occurrence, on: day, calendar: calendar),
            Recurrence.daysOverdue(occurrence: occurrence, on: day, calendar: calendar)
        )
    }

    /// Whether a task with `occurrence` is shown on `date`: today carries
    /// forward anything due or overdue; any other day shows only the task's
    /// exact next occurrence. Home, Schedule, and rescheduling all use this rule.
    static func isShown(occurrence: Date, on date: Date, today: Date, calendar: Calendar) -> Bool {
        calendar.isDate(date, inSameDayAs: today)
            ? Recurrence.isDue(occurrence: occurrence, on: date, calendar: calendar)
            : calendar.isDate(occurrence, inSameDayAs: date)
    }

    /// Active tasks bucketed by each of `dates`, by `isShown`.
    func tasksByDate(for dates: [Date]) -> [Date: [HouseholdTask]] {
        var map: [Date: [HouseholdTask]] = Dictionary(uniqueKeysWithValues: dates.map { ($0, []) })
        for task in active {
            guard let occurrence = occurrences[task.id] else { continue }
            for date in dates where Self.isShown(occurrence: occurrence, on: date, today: day, calendar: calendar) {
                map[date, default: []].append(task)
            }
        }
        return map
    }
}
