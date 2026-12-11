import XCTest
@testable import ADultingHD

@MainActor
final class StatsAggregatesTests: XCTestCase {
    private let now = TestFixtures.date(2025, 2, 11)

    func testMeAndHouseholdUseTheSameScopeForEveryTotal() {
        let store = DataStore.isolated()
        let me = store.profile
        let housemate = UserProfile()
        let home = Household.newLocal(name: "Home", members: [me, housemate])
        setHouseholds([home], active: home, in: store)
        let kitchen = task(room: "Kitchen")
        let otherKitchenTask = task(room: "kitchen")
        let personalTask = task(room: nil, isPersonal: true)
        store.tasks = [kitchen, otherKitchenTask, personalTask]
        store.completions = [
            TestFixtures.completion(taskId: kitchen.id, at: now, xp: 20, streakBonus: 5,
                                    profileId: me.id, householdId: home.id),
            TestFixtures.completion(taskId: otherKitchenTask.id, at: now, xp: 40,
                                    profileId: housemate.id, householdId: home.id),
            TestFixtures.completion(taskId: personalTask.id, at: now, xp: 10,
                                    profileId: me.id, householdId: home.id).asPersonal,
            TestFixtures.completion(taskId: kitchen.id, at: TestFixtures.date(2025, 2, 10), xp: 12)
        ]

        let personal = aggregates(in: store)
        XCTAssertEqual(personal.completionCount, 3)
        XCTAssertEqual(personal.recentDays(2).map(\.count), [1, 2])
        XCTAssertEqual(personal.recentDays(2).map(\.xp), [12, 35])
        XCTAssertEqual(personal.rooms.map(\.room), ["Kitchen", HouseholdTask.noRoomLabel])
        XCTAssertEqual(personal.rooms.map(\.count), [2, 1])

        let household = aggregates(in: store, showHousehold: true)
        XCTAssertEqual(household.completionCount, 4)
        XCTAssertEqual(household.recentDays(2).map(\.count), [1, 3])
        XCTAssertEqual(household.recentDays(2).map(\.xp), [12, 75])
        XCTAssertEqual(household.rooms.map(\.room), ["Kitchen", HouseholdTask.noRoomLabel])
        XCTAssertEqual(household.rooms.map(\.count), [3, 1])
    }

    func testSoloHouseholdUsesMeScopeEvenWithPreviousHouseholdSelection() {
        let store = DataStore.isolated()
        let home = Household.newLocal(name: "Solo", members: [store.profile])
        setHouseholds([home], active: home, in: store)
        let chore = task(room: "Kitchen")
        store.tasks = [chore]
        store.completions = [
            TestFixtures.completion(taskId: chore.id, at: now, profileId: store.profile.id, householdId: home.id),
            TestFixtures.completion(taskId: chore.id, at: now, profileId: UUID(), householdId: home.id)
        ]

        let solo = aggregates(in: store, showHousehold: true)
        XCTAssertEqual(solo.completionCount, 1)
        XCTAssertEqual(solo.recentDays(1).first?.count, 1)
        XCTAssertEqual(solo.recentDays(1).first?.xp, 20)
        XCTAssertEqual(solo.rooms.map(\.count), [1])
    }

    func testRoomTotalsRespectHouseholdAttributionAndDeletedTasks() {
        let store = DataStore.isolated()
        let firstHome = Household.newLocal(name: "First", members: [store.profile])
        let secondHome = Household.newLocal(name: "Second", members: [store.profile])
        setHouseholds([firstHome, secondHome], active: firstHome, in: store)
        let original = task(room: "Kitchen")
        var reused = original
        reused.room = "Garage"
        store.tasks = [original]
        store.completions = [
            TestFixtures.completion(taskId: original.id, at: now, xp: 10, householdId: firstHome.id),
            TestFixtures.completion(taskId: reused.id, at: now, xp: 40, householdId: secondHome.id),
            TestFixtures.completion(at: now, xp: 15, householdId: firstHome.id),
            TestFixtures.completion(at: now, xp: 99)
        ]

        let first = aggregates(in: store)
        XCTAssertEqual(first.completionCount, 2)
        XCTAssertEqual(first.recentDays(1).first?.count, 2)
        XCTAssertEqual(first.recentDays(1).first?.xp, 25)
        XCTAssertEqual(first.rooms.map(\.room), ["Kitchen"])
        XCTAssertEqual(first.rooms.map(\.count), [1])

        store.editHouseholdIndex { $0.activeHouseholdId = secondHome.id }
        store.tasks = [reused]
        let second = aggregates(in: store)
        XCTAssertEqual(second.completionCount, 1)
        XCTAssertEqual(second.recentDays(1).first?.count, 1)
        XCTAssertEqual(second.recentDays(1).first?.xp, 40)
        XCTAssertEqual(second.rooms.map(\.room), ["Garage"])
        XCTAssertEqual(second.rooms.map(\.count), [1])
    }

    func testEmptyHistoryProducesZeroFilledChartDays() {
        let store = DataStore.isolated()
        store.tasks = [task(room: "Kitchen")]

        let empty = aggregates(in: store)
        XCTAssertEqual(empty.completionCount, 0)
        XCTAssertTrue(empty.days.isEmpty)
        XCTAssertTrue(empty.rooms.isEmpty)
        let days = empty.recentDays(2)
        XCTAssertEqual(days.map(\.date), [
            TestFixtures.date(2025, 2, 10, hour: 0),
            TestFixtures.date(2025, 2, 11, hour: 0)
        ])
        XCTAssertEqual(days.map(\.count), [0, 0])
        XCTAssertEqual(days.map(\.xp), [0, 0])
    }

    private func aggregates(in store: DataStore, showHousehold: Bool = false) -> StatsAggregates {
        StatsAggregates(dataStore: store, showHousehold: showHousehold, now: now, calendar: TestFixtures.utc)
    }

    private func task(room: String?, isPersonal: Bool = false) -> HouseholdTask {
        HouseholdTask(id: UUID(), name: "Chore", description: "", room: room,
                      frequency: .unscheduled, estimatedMinutes: 5, difficulty: .easy,
                      supplies: [], isActive: true, isPersonal: isPersonal)
    }

    private func setHouseholds(_ households: [Household], active: Household, in store: DataStore) {
        store.editHouseholdIndex {
            $0.households = households
            $0.activeHouseholdId = active.id
        }
    }
}
