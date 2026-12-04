import XCTest
@testable import ADultingHD

final class DerivedTaskStateTests: XCTestCase {
    private let utc: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private func weekly(_ name: String, weekday: Int, createdAt: Date, isActive: Bool = true) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", category: .kitchen,
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: isActive, lastCompleted: nil
        )
        task.scheduledWeekdays = [weekday]
        task.createdAt = createdAt
        return task
    }

    // 2024-03-06 is a Wednesday (weekday 4).
    private lazy var wednesday = date(2024, 3, 6)
    private lazy var created = date(2024, 3, 3) // Sunday

    func testDueListsOverdueFirstAndSplitsOutOverdue() {
        let monday = weekly("Monday", weekday: 2, createdAt: created)
        let wednesdayTask = weekly("Wednesday", weekday: 4, createdAt: created)
        let friday = weekly("Friday", weekday: 6, createdAt: created)
        let paused = weekly("Paused", weekday: 2, createdAt: created, isActive: false)

        let state = DerivedTaskState(tasks: [wednesdayTask, friday, monday, paused], day: wednesday, calendar: utc)

        XCTAssertEqual(state.due.map(\.name), ["Monday", "Wednesday"])
        XCTAssertEqual(state.overdue.map(\.name), ["Monday"])
        XCTAssertFalse(state.active.contains { $0.id == paused.id })
    }

    func testRowStatusMatchesTheListsDay() {
        let monday = weekly("Monday", weekday: 2, createdAt: created)
        let state = DerivedTaskState(tasks: [monday], day: wednesday, calendar: utc)

        let status = state.status(of: monday)
        XCTAssertTrue(status.isDue)
        XCTAssertTrue(status.isOverdue)
        XCTAssertEqual(status.daysOverdue, 2)
    }

    func testTodayCarriesForwardAndOtherDaysShowExactOccurrence() {
        let monday = weekly("Monday", weekday: 2, createdAt: created)
        let friday = weekly("Friday", weekday: 6, createdAt: created)
        let state = DerivedTaskState(tasks: [monday, friday], day: wednesday, calendar: utc)
        let today = utc.startOfDay(for: wednesday)
        let thursday = utc.date(byAdding: .day, value: 1, to: today)!
        let fridayDay = utc.date(byAdding: .day, value: 2, to: today)!
        let lastMonday = utc.date(byAdding: .day, value: -2, to: today)!

        let byDate = state.tasksByDate(for: [lastMonday, today, thursday, fridayDay])

        XCTAssertEqual(byDate[today]?.map(\.name), ["Monday"])
        XCTAssertEqual(byDate[lastMonday]?.map(\.name), ["Monday"])
        XCTAssertEqual(byDate[thursday]?.map(\.name), [])
        XCTAssertEqual(byDate[fridayDay]?.map(\.name), ["Friday"])
    }

    func testIsShownIsTheRescheduleNoOpRule() {
        let today = utc.startOfDay(for: wednesday)
        let overdue = date(2024, 3, 4)
        XCTAssertTrue(DerivedTaskState.isShown(occurrence: overdue, on: today, today: today, calendar: utc))
        XCTAssertFalse(DerivedTaskState.isShown(occurrence: overdue, on: date(2024, 3, 7), today: today, calendar: utc))
        XCTAssertTrue(DerivedTaskState.isShown(occurrence: date(2024, 3, 8), on: date(2024, 3, 8), today: today, calendar: utc))
    }

    @MainActor
    func testDataStoreRebuildsAfterTasksChange() async throws {
        try StorageTestPreferences.preserve(in: self)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let data = DataStore(store: TaskStore(directory: root))
        await data.load()
        XCTAssertTrue(data.dueTasks.isEmpty)

        var task = HouseholdTask(
            id: UUID(), name: "Dishes", description: "", category: .kitchen,
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true, lastCompleted: nil
        )
        task.createdAt = Date().addingTimeInterval(-3 * 86_400)
        await data.addCustomTask(task)

        XCTAssertEqual(data.dueTasks.map(\.id), [task.id])
        XCTAssertTrue(data.dueStatus(of: task).isDue)
    }
}
