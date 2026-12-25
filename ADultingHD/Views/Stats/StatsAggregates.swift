import Foundation

struct StatsAggregates {
    struct Day {
        let date: Date
        var count = 0
        var xp = 0
    }

    let completionCount: Int
    let days: [Date: Day]
    let rooms: [(room: String, count: Int)]
    let today: Date
    let calendar: Calendar

    @MainActor
    init(dataStore: DataStore, showHousehold: Bool, now: Date, calendar: Calendar) {
        let includesEveryone = showHousehold && dataStore.hasMultipleAssignees
        self.init(
            householdCompletions: dataStore.activeHouseholdCompletions,
            tasks: dataStore.tasks,
            profileID: includesEveryone ? nil : dataStore.profile.id,
            now: now,
            calendar: calendar
        )
    }

    /// A nil profile includes the whole household, including personal activity
    /// visible on this device. The household leaderboard has its own scope.
    init(
        householdCompletions: [TaskCompletion],
        tasks: [HouseholdTask],
        profileID: UUID?,
        now: Date,
        calendar: Calendar
    ) {
        self.calendar = calendar
        today = calendar.startOfDay(for: now)

        var roomByTaskID: [UUID: String] = [:]
        for (room, roomTasks) in HouseholdTask.groupedByRoom(tasks, room: \.room) {
            for task in roomTasks {
                roomByTaskID[task.id] = room
            }
        }

        var completionCount = 0
        var days: [Date: Day] = [:]
        var roomCounts: [String: Int] = [:]
        for completion in householdCompletions {
            if let profileID, !completion.isBy(profileID) { continue }
            completionCount = completionCount.saturatingAdding(1)
            let date = calendar.startOfDay(for: completion.completedAt)
            var day = days[date] ?? Day(date: date)
            day.count = day.count.saturatingAdding(1)
            day.xp = day.xp.saturatingAdding(max(0, completion.totalXP))
            days[date] = day
            if let room = roomByTaskID[completion.taskId] {
                roomCounts[room] = (roomCounts[room] ?? 0).saturatingAdding(1)
            }
        }

        self.completionCount = completionCount
        self.days = days
        rooms = roomCounts.map { (room: $0.key, count: $0.value) }
            .sorted { $0.room.localizedCaseInsensitiveCompare($1.room) == .orderedAscending }
    }

    func recentDays(_ count: Int) -> [Day] {
        (0..<count).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return days[date] ?? Day(date: date)
        }
    }
}
