import Foundation

// MARK: - Checklist Item

struct ChecklistItem: Codable, Identifiable, Hashable {
    var id: UUID
    var text: String
    var instructions: String

    init(id: UUID = UUID(), text: String, instructions: String = "") {
        self.id = id
        self.text = text
        self.instructions = instructions
    }
}

// MARK: - Household Task

struct HouseholdTask: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var description: String
    /// Optional, user-editable room or context. This is deliberately a
    /// string rather than an enum so adding "Mudroom" or "Mom's office"
    /// never requires an app update or loses data during decoding.
    var room: String?
    var frequency: TaskFrequency
    var estimatedMinutes: Int
    var difficulty: Difficulty
    var supplies: [String]
    var isActive: Bool
    var lastCompleted: Date?
    /// When this task was added. Defaults to "now" for newly created tasks
    /// (including legacy JSON/CloudKit records that predate this field, via
    /// Codable's default-value fallback for a missing key). Used only as
    /// the recurrence anchor for a task that has never been completed — see
    /// `Recurrence.nextOccurrence`. `DataStore.updateTask` resets it to
    /// "now" whenever a never-completed task's recurrence rule changes, so
    /// editing a schedule always gives it a fresh start rather than
    /// re-anchoring to a stale creation date.
    var createdAt: Date = Date()
    /// Profile id of the member who should complete this task by default.
    /// Optional: `nil` means "anyone in the household." Populated via the
    /// assignee picker once the household has more than one member (members
    /// only arrive via CloudKit share acceptance).
    var defaultAssigneeId: UUID? = nil
    /// A task that belongs only to the current user. Personal tasks stay in
    /// the user's local workspace and cannot be assigned to another member
    /// when household sharing is enabled.
    var isPersonal: Bool = false
    /// Apple weekday ints (1 = Sunday … 7 = Saturday) the task is scheduled on.
    /// Empty for daily/monthly-family frequencies. Count matches
    /// `frequency.weekdayCount` when set.
    var scheduledWeekdays: [Int] = []
    /// Day of month (1…28) for monthly/quarterly/semi-annual/yearly tasks.
    var scheduledDayOfMonth: Int? = nil
    /// Month (1…12) for yearly tasks.
    var scheduledMonth: Int? = nil
    /// Ordered steps the user ticks off while completing the task. Empty
    /// for simple single-action tasks.
    var checklist: [ChecklistItem] = []
    /// One-off manual reschedule set by dragging a task to a different day
    /// in `ScheduleView`'s week view (see issue #25). When set,
    /// `nextOccurrence` returns this date directly instead of deriving one
    /// from `frequency`/`scheduledWeekdays`/`scheduledDayOfMonth` — the
    /// override moves a single occurrence, never the recurring schedule
    /// itself. `DataStore.completeTask` clears it on completion so the next
    /// occurrence resumes the normal cadence computed from that completion.
    /// If left uncompleted, the moved occurrence is just as fixed as any
    /// normal occurrence: it becomes overdue via carry-forward once the
    /// moved-to day passes, same as `Recurrence`'s existing semantics.
    var scheduledOverrideDate: Date? = nil
    /// The built-in template this task was added from ("catalog:<name>" or
    /// "seasonal:<name>"), kept through renames. Local only, like
    /// `createdAt`: it is not in the CloudKit schema.
    var templateID: String? = nil
    /// Profile id of whoever added the task on this device. Local only, so
    /// a housemate's tasks arrive without it.
    var createdBy: UUID? = nil

    init(
        id: UUID,
        name: String,
        description: String,
        room: String? = nil,
        frequency: TaskFrequency,
        estimatedMinutes: Int,
        difficulty: Difficulty,
        supplies: [String],
        isActive: Bool,
        lastCompleted: Date? = nil,
        createdAt: Date = Date(),
        defaultAssigneeId: UUID? = nil,
        isPersonal: Bool = false,
        scheduledWeekdays: [Int] = [],
        scheduledDayOfMonth: Int? = nil,
        scheduledMonth: Int? = nil,
        checklist: [ChecklistItem] = [],
        scheduledOverrideDate: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.room = Self.normalizedRoom(room)
        self.frequency = frequency
        self.estimatedMinutes = estimatedMinutes
        self.difficulty = difficulty
        self.supplies = supplies
        self.isActive = isActive
        self.lastCompleted = lastCompleted
        self.createdAt = createdAt
        self.defaultAssigneeId = defaultAssigneeId
        self.isPersonal = isPersonal
        self.scheduledWeekdays = scheduledWeekdays
        self.scheduledDayOfMonth = scheduledDayOfMonth
        self.scheduledMonth = scheduledMonth
        self.checklist = checklist
        self.scheduledOverrideDate = scheduledOverrideDate
    }

    /// A no-schedule task with no one-time date: there is nothing to be due
    /// on, so it is neither due work nor "done" until it is completed.
    private var isOpenEnded: Bool { frequency == .unscheduled && scheduledOverrideDate == nil }

    /// Recurs on fixed weekdays or a fixed day of the month, rather than a
    /// number of days after the last completion.
    var hasFixedScheduleDay: Bool { !scheduledWeekdays.isEmpty || scheduledDayOfMonth != nil }

    /// Not yet done, no date: listed under Home's "Anytime", never counted as due.
    var isAnytime: Bool { isActive && isOpenEnded && lastCompleted == nil }

    /// A one-time task that has been completed and has no new date.
    var isDoneOneTime: Bool { isOpenEnded && lastCompleted != nil }

    static let maxEstimatedMinutes = 10_080

    var xpReward: Int {
        Self.computeXP(difficulty: difficulty, frequency: frequency, estimatedMinutes: estimatedMinutes)
    }

    static func computeXP(difficulty: Difficulty, frequency: TaskFrequency, estimatedMinutes: Int) -> Int {
        let baseXP = difficulty.rawValue * 10
        let frequencyMultiplier = max(1, frequency.days / 7)
        let timeBonus = estimatedMinutes.clamped(to: 0...maxEstimatedMinutes) / 10
        return baseXP + (frequencyMultiplier * 5) + (timeBonus * 2)
    }

    func sanitized() -> HouseholdTask {
        var copy = self
        copy.estimatedMinutes = estimatedMinutes.clamped(to: 0...Self.maxEstimatedMinutes)
        return copy
    }

    static func parseSupplies(from text: String) -> [String] {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func normalizedRoom(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.caseInsensitiveCompare(noRoomLabel) != .orderedSame
        else { return nil }
        return trimmed
    }

    /// Converts the closed legacy category field to an optional room. Legacy
    /// `General` meant no category, while an explicitly stored new `room` of
    /// "General" is a valid user-entered context and must remain intact.
    static func roomFromLegacyCategory(_ value: String?) -> String? {
        guard let room = normalizedRoom(value),
              room.caseInsensitiveCompare(TaskCategory.general.rawValue) != .orderedSame
        else { return nil }
        return room
    }

    /// Stable comparison identity for a freeform room. The stored spelling is
    /// preserved for display and persistence, while grouping and filtering
    /// treat case/diacritic variants as the same room.
    static func roomIdentity(_ value: String?) -> String? {
        normalizedRoom(value)?.nameKey
    }

    /// Whether two freeform room names name the same room.
    static func isSameRoom(_ a: String?, _ b: String?) -> Bool {
        roomIdentity(a) == roomIdentity(b)
    }

    /// Deduplicates room names for filter chips while preserving the first
    /// user-entered spelling as the display value.
    static func distinctRooms(_ values: [String?]) -> [String] {
        var roomsByIdentity: [String: String] = [:]
        for value in values {
            guard let room = normalizedRoom(value), let identity = roomIdentity(room) else { continue }
            if roomsByIdentity[identity] == nil { roomsByIdentity[identity] = room }
        }
        return roomsByIdentity.values.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    /// Label for a task with no room, wherever rooms are listed.
    static let noRoomLabel = "No Room"

    /// Groups values using the same room identity as filters. Missing rooms
    /// receive `noRoomLabel`.
    static func groupedByRoom<Value>(
        _ values: [Value],
        room roomForValue: (Value) -> String?
    ) -> [(String, [Value])] {
        var groups: [String: (displayName: String, values: [Value])] = [:]
        for value in values {
            let room = normalizedRoom(roomForValue(value))
            let identity = roomIdentity(room).map { "room:\($0)" } ?? "missing-room"
            let displayName = room ?? noRoomLabel
            if groups[identity] == nil { groups[identity] = (displayName, []) }
            groups[identity]?.values.append(value)
        }
        return groups.values
            .map { ($0.displayName, $0.values) }
            .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    var roomDisplayName: String { Self.normalizedRoom(room) ?? Self.noRoomLabel }

    /// The fixed day this task's occurrence falls on — see
    /// `Recurrence.nextOccurrence` for the full model, including how
    /// `scheduledOverrideDate` takes precedence over the computed schedule.
    /// `nil` for inactive tasks, which are never due.
    func nextOccurrence(calendar: Calendar = .current) -> Date? {
        guard isActive else { return nil }
        return Recurrence.nextOccurrence(
            frequency: frequency,
            scheduledWeekdays: scheduledWeekdays,
            scheduledDayOfMonth: scheduledDayOfMonth,
            scheduledMonth: scheduledMonth,
            lastCompleted: lastCompleted,
            createdAt: createdAt,
            scheduledOverrideDate: scheduledOverrideDate,
            calendar: calendar
        )
    }

    /// Is this task due on or before the given reference date? Inactive
    /// tasks are never due. A missed occurrence stays due on every
    /// subsequent day (carry-forward) until it's completed — the occurrence
    /// date doesn't move just because time passes.
    func isDue(on referenceDate: Date, calendar: Calendar = .current) -> Bool {
        guard let occurrence = nextOccurrence(calendar: calendar) else { return false }
        return Recurrence.isDue(occurrence: occurrence, on: referenceDate, calendar: calendar)
    }

    /// Has this task's occurrence already passed as of the given reference
    /// date? A never-completed task is not overdue until its first
    /// occurrence has passed (see `Recurrence.nextOccurrence`).
    func isOverdue(on referenceDate: Date, calendar: Calendar = .current) -> Bool {
        guard let occurrence = nextOccurrence(calendar: calendar) else { return false }
        return Recurrence.isOverdue(occurrence: occurrence, on: referenceDate, calendar: calendar)
    }

    /// Whole calendar days this task has been overdue as of the given
    /// reference date. Zero when not overdue. Used for "longest-missed
    /// first" sort order and the overdue-age badge in the UI.
    func daysOverdue(on referenceDate: Date = Date(), calendar: Calendar = .current) -> Int {
        guard let occurrence = nextOccurrence(calendar: calendar) else { return 0 }
        return Recurrence.daysOverdue(occurrence: occurrence, on: referenceDate, calendar: calendar)
    }

    /// `isDue`, `isOverdue`, and `daysOverdue` as of a single reference
    /// date, computed from one `nextOccurrence()` lookup. Prefer this over
    /// calling the three separately when a view needs more than one of
    /// them — e.g. a row that shows both an overdue badge and a day count.
    /// The stored fields that fully determine `Recurrence.nextOccurrence`'s
    /// schedule — everything except `lastCompleted`/`createdAt`. Equal
    /// values mean two tasks (or a task before/after an edit) compute the
    /// same occurrence given the same completion history. Used by
    /// `DataStore.updateTask` to detect a recurrence-rule change without
    /// re-deriving which fields matter.
    struct RecurrenceRule: Equatable {
        let frequency: TaskFrequency
        let scheduledWeekdays: [Int]
        let scheduledDayOfMonth: Int?
        let scheduledMonth: Int?
    }

    var recurrenceRule: RecurrenceRule {
        RecurrenceRule(frequency: frequency, scheduledWeekdays: scheduledWeekdays, scheduledDayOfMonth: scheduledDayOfMonth, scheduledMonth: scheduledMonth)
    }

    /// This task with the changes that turned `original` into `edited`, so an
    /// edit made on an older copy keeps what has changed since. The schedule,
    /// with its one-off date, is one field. Completion progress and local-only
    /// fields never come from an edit.
    func applyingEdit(from original: HouseholdTask, to edited: HouseholdTask) -> HouseholdTask {
        var task = self
        func apply<Value: Equatable>(_ field: WritableKeyPath<HouseholdTask, Value>) {
            guard edited[keyPath: field] != original[keyPath: field] else { return }
            task[keyPath: field] = edited[keyPath: field]
        }
        apply(\.name)
        apply(\.description)
        apply(\.room)
        apply(\.estimatedMinutes)
        apply(\.difficulty)
        apply(\.supplies)
        apply(\.isActive)
        apply(\.isPersonal)
        apply(\.defaultAssigneeId)
        apply(\.checklist)
        if edited.recurrenceRule != original.recurrenceRule
            || edited.scheduledOverrideDate != original.scheduledOverrideDate {
            task.frequency = edited.frequency
            task.scheduledWeekdays = edited.scheduledWeekdays
            task.scheduledDayOfMonth = edited.scheduledDayOfMonth
            task.scheduledMonth = edited.scheduledMonth
            task.scheduledOverrideDate = edited.scheduledOverrideDate
        }
        return task
    }

    /// Applies the concrete defaults used when a catalog or starter task is
    /// added without an explicit schedule. This keeps weekly tasks anchored to
    /// a real day instead of silently falling back to "due immediately, then
    /// every seven days."
    func withDefaultSchedule() -> HouseholdTask {
        var copy = self
        if copy.frequency.weekdayCount > 0 && copy.scheduledWeekdays.isEmpty {
            copy.scheduledWeekdays = copy.frequency.defaultWeekdays
        }
        return copy
    }

    var dueDate: Date? { nextOccurrence() }

    /// Human-readable description of when this task recurs — used in lists
    /// and detail views. Returns `nil` when no specific day is set.
    var scheduleSummary: String? {
        switch frequency {
        case .unscheduled:
            return scheduledOverrideDate?.formatted(date: .abbreviated, time: .omitted)
        case .daily:
            return nil
        case .weekly, .biweekly, .twiceWeekly:
            guard !scheduledWeekdays.isEmpty else { return nil }
            let days = Weekday.label(for: scheduledWeekdays)
            switch frequency {
            case .twiceWeekly: return days
            case .biweekly: return "every other \(days)"
            default: return days
            }
        case .monthly, .quarterly, .semiannually:
            guard let dom = scheduledDayOfMonth else { return nil }
            return "day \(dom)"
        case .yearly:
            guard let dom = scheduledDayOfMonth, let month = scheduledMonth else { return nil }
            return "\(shortMonthName(month)) \(dom)"
        }
    }

    func daysSinceLastCompleted(asOf day: Date, calendar: Calendar) -> Int? {
        guard let last = lastCompleted else { return nil }
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: last), to: calendar.startOfDay(for: day)).day
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: HouseholdTask, rhs: HouseholdTask) -> Bool {
        lhs.id == rhs.id
    }

    /// Whether this task matches an `AssigneeFilter` chip selection, given the
    /// current device user's profile id. `.all` always matches; `.mine`
    /// matches personal tasks or tasks explicitly assigned to
    /// `currentProfileId`; `.unassigned` matches only household tasks with no
    /// default assignee.
    func matches(_ filter: AssigneeFilter, currentProfileId: UUID) -> Bool {
        switch filter {
        case .all: return true
        case .mine: return isPersonal || defaultAssigneeId == currentProfileId
        case .unassigned: return !isPersonal && defaultAssigneeId == nil
        case .member(let id): return isPersonal ? id == currentProfileId : defaultAssigneeId == id
        }
    }
}

// MARK: - Array Extensions

extension Array where Element == HouseholdTask {
    var totalMinutes: Int {
        reduce(0) { $0.saturatingAdding($1.estimatedMinutes.clamped(to: 0...HouseholdTask.maxEstimatedMinutes)) }
    }
    var totalXP: Int { reduce(0) { $0.saturatingAdding(Swift.max(0, $1.xpReward)) } }
}
