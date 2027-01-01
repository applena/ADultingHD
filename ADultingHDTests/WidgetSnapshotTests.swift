import XCTest
@testable import ADultingHD

@MainActor
final class WidgetSnapshotTests: XCTestCase {
    private func makeDefaults() throws -> (name: String, values: UserDefaults) {
        let name = "net.shadowpuppet.ADultingHD.WidgetSnapshotTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return (name, defaults)
    }

    private func makeStore(
        widgetDefaults: UserDefaults,
        reload: @escaping @MainActor () -> Void
    ) throws -> DataStore {
        DataStore(
            store: TaskStore(directory: try temporaryDirectory()),
            defaults: try makeDefaults().values,
            widgetDefaults: widgetDefaults,
            reloadWidgetTimelines: reload
        )
    }

    private func dueTask(named name: String, asOf date: Date) throws -> HouseholdTask {
        var task = try XCTUnwrap(makeOnboardingCustomTask(named: name))
        task.scheduledOverrideDate = date
        return task
    }

    func testDefaultSnapshotDoesNotWriteAndChangedSnapshotClearsNextTask() throws {
        let (suite, defaults) = try makeDefaults()

        func publish(nextTaskName: String?) -> Bool {
            SharedDefaults.updateWidgetData(
                in: defaults, dueTasks: 0, streak: 0, level: 0, levelTitle: "Rookie Roommate",
                xpProgress: 0, totalXP: 0, todayCompleted: 0, nextTaskName: nextTaskName
            )
        }

        XCTAssertFalse(publish(nextTaskName: nil))
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
        XCTAssertTrue(publish(nextTaskName: "Dust the bookshelf"))
        XCTAssertEqual(defaults.string(forKey: "widget_nextTask"), "Dust the bookshelf")
        XCTAssertFalse(publish(nextTaskName: "Dust the bookshelf"))
        XCTAssertTrue(publish(nextTaskName: nil))
        XCTAssertNil(defaults.object(forKey: "widget_nextTask"))
        XCTAssertFalse(publish(nextTaskName: nil))
    }

    func testLoadAndReloadPublishPersistedTasksOnlyWhenSnapshotChanges() async throws {
        let (_, defaults) = try makeDefaults()
        var reloadCount = 0
        let dataStore = try makeStore(widgetDefaults: defaults) { reloadCount += 1 }
        let index = TestFixtures.householdIndex(named: "Kitchen")
        let homeID = index.activeHouseholdId
        let task = try dueTask(named: "Clean the stove", asOf: dataStore.currentDay)
        await dataStore.store.saveHouseholdIndex(index)
        await dataStore.store.saveTasks([task], for: homeID, mirror: .all)

        await dataStore.load()
        XCTAssertEqual(defaults.integer(forKey: "widget_dueTasks"), 1)
        XCTAssertEqual(defaults.string(forKey: "widget_nextTask"), task.name)
        XCTAssertEqual(reloadCount, 1)

        await dataStore.load()
        XCTAssertEqual(reloadCount, 1)

        await dataStore.store.saveTasks([], for: homeID, mirror: .all)
        await dataStore.load()
        XCTAssertEqual(defaults.integer(forKey: "widget_dueTasks"), 0)
        XCTAssertNil(defaults.object(forKey: "widget_nextTask"))
        XCTAssertEqual(reloadCount, 2)
    }

    func testOnboardingAndTaskEditsRefreshOnlyWidgetVisibleChanges() async throws {
        let (_, defaults) = try makeDefaults()
        var reloadCount = 0
        let dataStore = try makeStore(widgetDefaults: defaults) { reloadCount += 1 }
        await dataStore.load()

        let catalogTask = try XCTUnwrap(taskCatalog.first)
        await dataStore.seedOnboardingTasks(recommendedTasks: [catalogTask])
        var task = try XCTUnwrap(dataStore.tasks.first)
        XCTAssertEqual(defaults.string(forKey: "widget_nextTask"), catalogTask.name)
        XCTAssertEqual(reloadCount, 1)

        let anytimeTask = try XCTUnwrap(makeOnboardingCustomTask(named: "Sort the toolbox"))
        await dataStore.addCustomTask(anytimeTask)
        XCTAssertEqual(dataStore.tasks.count, 2)
        XCTAssertEqual(reloadCount, 1)

        task.name = "Renamed chore"
        await dataStore.updateTask(task)
        XCTAssertEqual(defaults.integer(forKey: "widget_dueTasks"), 1)
        XCTAssertEqual(defaults.string(forKey: "widget_nextTask"), task.name)
        XCTAssertEqual(reloadCount, 2)

        await dataStore.toggleTask(task)
        XCTAssertNil(defaults.object(forKey: "widget_nextTask"))
        XCTAssertEqual(reloadCount, 3)
        await dataStore.toggleTask(try XCTUnwrap(dataStore.tasks.first { $0.id == task.id }))
        XCTAssertEqual(defaults.string(forKey: "widget_nextTask"), task.name)
        XCTAssertEqual(reloadCount, 4)

        let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: dataStore.currentDay))
        let moved = await dataStore.rescheduleTask(task, to: tomorrow)
        XCTAssertTrue(moved)
        XCTAssertEqual(defaults.integer(forKey: "widget_dueTasks"), 0)
        XCTAssertNil(defaults.object(forKey: "widget_nextTask"))
        XCTAssertEqual(reloadCount, 5)

        let newTask = try dueTask(named: "Clear the table", asOf: dataStore.currentDay)
        await dataStore.addCustomTask(newTask)
        XCTAssertEqual(defaults.string(forKey: "widget_nextTask"), newTask.name)
        await dataStore.deleteTask(newTask)
        XCTAssertNil(defaults.object(forKey: "widget_nextTask"))
        XCTAssertEqual(reloadCount, 7)
    }

    func testCompletionHouseholdSwitchAndResetPublishCurrentWorkspace() async throws {
        let (_, defaults) = try makeDefaults()
        var reloadCount = 0
        let dataStore = try makeStore(widgetDefaults: defaults) { reloadCount += 1 }
        await dataStore.load()
        let originalHome = dataStore.activeHouseholdId
        let task = try dueTask(named: "Wash the dishes", asOf: dataStore.currentDay)
        await dataStore.addCustomTask(task)
        await dataStore.completeTask(task)
        XCTAssertEqual(defaults.integer(forKey: "widget_todayCompleted"), 1)
        XCTAssertGreaterThan(defaults.integer(forKey: "widget_totalXP"), 0)
        XCTAssertNil(defaults.object(forKey: "widget_nextTask"))
        XCTAssertEqual(reloadCount, 2)

        await dataStore.createHousehold(name: "Second Home")
        XCTAssertEqual(defaults.integer(forKey: "widget_todayCompleted"), 0)
        XCTAssertEqual(reloadCount, 3)
        await dataStore.switchHousehold(to: originalHome)
        XCTAssertEqual(defaults.integer(forKey: "widget_todayCompleted"), 1)
        XCTAssertEqual(reloadCount, 4)

        let remainingTask = try dueTask(named: "Dry the dishes", asOf: dataStore.currentDay)
        await dataStore.addCustomTask(remainingTask)
        try await dataStore.resetAll()
        XCTAssertEqual(defaults.integer(forKey: "widget_todayCompleted"), 0)
        XCTAssertEqual(defaults.integer(forKey: "widget_totalXP"), 0)
        XCTAssertEqual(defaults.integer(forKey: "widget_dueTasks"), 0)
        XCTAssertNil(defaults.object(forKey: "widget_nextTask"))
        XCTAssertEqual(reloadCount, 6)
    }
}
