import XCTest
@testable import ADultingHD

/// The push queue on its own, without a `DataStore`.
@MainActor
final class HouseholdSyncCoordinatorTests: XCTestCase {
    private var database: FakeRecordDatabase!
    private var coordinator: HouseholdSyncCoordinator!
    private var household: Household!
    private var store: TaskStore!
    private var results: [Bool] = []

    override func setUp() async throws {
        try await super.setUp()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        database = FakeRecordDatabase()
        store = TaskStore(directory: root)
        coordinator = HouseholdSyncCoordinator(
            ckSync: CloudKitSync(owned: database, joined: FakeRecordDatabase()),
            store: store
        )
        coordinator.onPushFinished = { [weak self] failed in self?.results.append(failed) }
        household = Household.newLocal(name: "Shared", members: [])
        household.shareRecordName = "cloudkit.share"
    }

    private func task(_ name: String) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
    }

    private func snapshot(
        tasks: [HouseholdTask] = [], completions: [TaskCompletion] = [], profile: UserProfile,
        supplyStock: [String: SupplyStock] = [:]
    ) -> HouseholdSyncCoordinator.Snapshot {
        .init(
            target: household, tasks: tasks, completions: completions,
            profile: profile, supplyStock: supplyStock
        )
    }

    func testOnlyWhatChangedSinceTheLastPushIsSent() async {
        let profile = UserProfile()
        let dishes = task("Dishes")
        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await coordinator.waitForPushes()
        database.reset()

        var renamed = dishes
        renamed.name = "Wash dishes"
        let laundry = task("Laundry")
        coordinator.enqueue(snapshot(tasks: [renamed, laundry], profile: profile))
        coordinator.enqueue(snapshot(tasks: [renamed, laundry], profile: profile))
        await coordinator.waitForPushes()

        let savedTasks = database.savedRecords.filter { $0.recordType == RecordType.task }
        XCTAssertEqual(Set(savedTasks.map(\.recordID.recordName)), [dishes.id.uuidString, laundry.id.uuidString])
        XCTAssertEqual(savedTasks.count, 2, "The repeated save sends nothing")
        XCTAssertEqual(results, [false, false])
    }

    func testAFailedPushIsReportedAndRetriedOnTheNextSave() async {
        let profile = UserProfile()
        var completion = TestFixtures.completion()
        completion.householdId = household.id
        database.rejectedRecordNames = [completion.id.uuidString]

        coordinator.enqueue(snapshot(completions: [completion], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertEqual(results, [true])

        database.rejectedRecordNames = []
        database.reset()
        coordinator.enqueue(snapshot(completions: [completion], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertEqual(database.savedRecords.map(\.recordID.recordName), [completion.id.uuidString])
        XCTAssertEqual(results, [true, false])
    }

    func testQueuedDeletionsAreSentOnceAndForgotten() async {
        let profile = UserProfile()
        let gone = UUID()
        await coordinator.queueDeletion(of: [gone], in: household.id)

        coordinator.enqueue(snapshot(profile: profile))
        coordinator.enqueue(snapshot(profile: profile))
        await coordinator.waitForPushes()

        XCTAssertEqual(database.requests.flatMap(\.deleted), [gone.uuidString])
        let state = await coordinator.syncState(for: household.id)
        XCTAssertTrue(state.pendingDeletions.isEmpty)
    }

    /// Made personal, then shared again before the deletion was sent: the
    /// deletion is dropped and the task is sent again in full.
    func testACancelledDeletionIsNotSentAndTheTaskIsResent() async {
        let profile = UserProfile()
        let journal = task("Journal")
        coordinator.enqueue(snapshot(tasks: [journal], profile: profile))
        await coordinator.waitForPushes()
        database.reset()

        await coordinator.queueDeletion(of: [journal.id], in: household.id)
        await coordinator.cancelDeletion(of: journal.id, in: household.id)
        coordinator.enqueue(snapshot(tasks: [journal], profile: profile))
        await coordinator.waitForPushes()

        XCTAssertEqual(database.requests.flatMap(\.deleted), [])
        XCTAssertEqual(database.requests.flatMap(\.saved), [journal.id.uuidString])
    }

    func testPulledAndSharedRecordsAreNotSentBack() async {
        let profile = UserProfile()
        let pulled = task("Dishes")
        let gone = task("Laundry")
        coordinator.recordShareSnapshot(
            of: household.id, tasks: [gone], completionIDs: [], profile: profile,
            supplyStock: ["Soap": .low]
        )
        coordinator.recordPull(
            into: household.id, remotelyDeleted: [gone.id], tasks: [pulled], completionIDs: [],
            supplyStock: ["Soap": .out]
        )

        coordinator.enqueue(snapshot(tasks: [pulled], profile: profile, supplyStock: ["Soap": .out]))
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.isEmpty, "Nothing differs from what the zone holds")

        coordinator.forgetMirror(of: household.id)
        coordinator.enqueue(snapshot(tasks: [pulled], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertFalse(database.requests.isEmpty, "A forgotten mirror sends everything again")
    }

    /// A push still in flight when its household is removed must not leave
    /// state behind for it.
    func testForgettingAHouseholdDropsItsStateEvenWithAPushInFlight() async {
        let profile = UserProfile()
        let dishes = task("Dishes")
        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await coordinator.queueDeletion(of: [UUID()], in: household.id)
        let stored = await store.loadCloudSyncState(for: household.id)
        let coordinator: HouseholdSyncCoordinator = coordinator, householdID = household.id
        let forgotten = expectation(description: "forgotten mid-deletion")
        database.whileDeleting = {
            coordinator.forget(householdID: householdID)
            forgotten.fulfill()
        }

        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await coordinator.waitForPushes()

        await fulfillment(of: [forgotten], timeout: 0)
        let afterPush = await store.loadCloudSyncState(for: household.id)
        XCTAssertEqual(afterPush, stored, "The forgotten push wrote nothing")
        var onDisk = CloudSyncState()
        onDisk.seenRecordIDs = [UUID()]
        await store.saveCloudSyncState(onDisk, for: household.id)
        let state = await coordinator.syncState(for: household.id)
        XCTAssertEqual(state, onDisk, "Nothing was cached for the forgotten household")

        database.whileDeleting = nil
        database.reset()
        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.flatMap(\.saved).contains(dishes.id.uuidString), "The mirror was dropped")
    }
}
