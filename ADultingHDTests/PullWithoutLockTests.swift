import CloudKit
import XCTest
@testable import ADultingHD

/// A pull downloads without holding the workspace lock, so the user can act
/// meanwhile, and nothing done in that time is undone by what it fetched.
@MainActor
final class PullWithoutLockTests: XCTestCase {
    private var database: GatedRecordDatabase!

    override func setUp() async throws {
        try await super.setUp()
        database = GatedRecordDatabase()
        let defaults = TestFixtures.defaults
        let sharingWasEnabled = defaults.bool(forKey: PrefKey.householdSharingEnabled)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        addTeardownBlock {
            if !sharingWasEnabled { defaults.removeObject(forKey: PrefKey.householdSharingEnabled) }
        }
    }

    private func task(_ name: String) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
    }

    /// A store whose homes are all shared, with the first one open and pulled.
    private func makeStore(_ homes: [Household]) async throws -> DataStore {
        let files = TaskStore(directory: try temporaryDirectory())
        await DataStore.isolated(store: files).load()
        let loaded = await files.loadHouseholdIndex()
        var index = try XCTUnwrap(loaded)
        index.households = homes
        index.activeHouseholdId = homes[0].id
        await files.saveHouseholdIndex(index)

        let data = DataStore.isolated(store: files, ckSync: CloudKitSync(owned: database, joined: database))
        await data.load()
        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        await data.waitForCloudPushes()
        return data
    }

    private func sharedHome(_ name: String = "Shared") -> Household {
        var home = Household.newLocal(name: name, members: [])
        home.shareRecordName = "cloudkit.share"
        return home
    }

    /// A store with one shared home holding an uploaded chore.
    private func makeStore(with chore: HouseholdTask) async throws -> DataStore {
        let data = try await makeStore([sharedHome()])
        await data.addCustomTask(chore)
        await data.waitForCloudPushes()
        return data
    }

    /// Runs `action`, failing instead of hanging when it waits for something
    /// the test still holds. Await the returned task once that is released.
    @discardableResult
    private func expectToFinish(
        _ description: String, _ action: @escaping @MainActor () async -> Void
    ) async -> Task<Void, Never> {
        let finished = expectation(description: description)
        let running = Task {
            await action()
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        return running
    }

    /// Pulls, running `action` while the first fetch is open.
    private func pull(
        _ data: DataStore, holding stage: GatedRecordDatabase.Stage = .read,
        while action: @escaping @MainActor () async -> Void
    ) async -> Bool {
        let fetch = database.holdNextFetch(stage)
        let pull = Task { await data.pullFromCloudKit() }
        await fulfillment(of: [fetch.reached], timeout: 10)
        let running = await expectToFinish("acted during the fetch", action)
        fetch.release()
        await running.value
        let succeeded = await pull.value
        await data.waitForCloudPushes()
        return succeeded
    }

    private func zoneTaskNames() -> [String] {
        (database.base.stored[RecordType.task] ?? []).compactMap { $0["name"] as? String }.sorted()
    }

    func testAChoreIsCompletedWhileAFetchIsStillOpen() async throws {
        let dishes = task("Dishes")
        let data = try await makeStore(with: dishes)

        let fetch = database.holdNextFetch()
        let pull = Task { await data.pullFromCloudKit() }
        await fulfillment(of: [fetch.reached], timeout: 10)
        let tap = await expectToFinish("completed") { await data.completeTask(dishes) }
        XCTAssertEqual(data.completions.map(\.taskId), [dishes.id])
        XCTAssertGreaterThan(data.profile.totalXP, 0)

        fetch.release()
        await tap.value
        let pulled = await pull.value
        await data.waitForCloudPushes()
        XCTAssertTrue(pulled)
        XCTAssertEqual(data.completions.map(\.taskId), [dishes.id])
        XCTAssertNotNil(data.tasks.first?.lastCompleted)
        XCTAssertNil(data.cloudSyncProblems[data.activeHouseholdId])
    }

    func testARenameUploadedDuringTheFetchIsKept() async throws {
        let dishes = task("Dishes"), laundry = task("Laundry")
        let data = try await makeStore(with: dishes)
        let zone = CKRecordZone.ID(zoneName: data.activeHousehold.zoneName)
        database.base.stored[RecordType.task]?.append(laundry.toCKRecord(zoneID: zone))
        let fetchesBefore = database.fetchCount

        let pulled = await pull(data) {
            var renamed = dishes
            renamed.name = "Wash dishes"
            await data.updateTask(renamed)
            await data.waitForCloudPushes()
            XCTAssertEqual(self.zoneTaskNames(), ["Laundry", "Wash dishes"], "The rename landed before the merge")
        }

        XCTAssertTrue(pulled)
        XCTAssertEqual(data.tasks.map(\.name).sorted(), ["Laundry", "Wash dishes"])
        XCTAssertEqual(zoneTaskNames(), ["Laundry", "Wash dishes"])
        XCTAssertEqual(database.fetchCount, fetchesBefore + 2, "The outdated fetch was replaced by one more")
        XCTAssertEqual(
            database.base.zoneFetches.last?.changed, [dishes.id.uuidString],
            "The dropped fetch stayed cached, so the next one asked only for what changed since"
        )
    }

    func testAChoreDeletedDuringTheFetchStaysDeleted() async throws {
        let dishes = task("Dishes")
        let data = try await makeStore(with: dishes)

        let pulled = await pull(data) {
            await data.deleteTask(dishes)
            await data.waitForCloudPushes()
            XCTAssertEqual(self.zoneTaskNames(), [], "The deletion landed before the merge")
        }

        XCTAssertTrue(pulled)
        XCTAssertTrue(data.tasks.isEmpty)
        XCTAssertEqual(zoneTaskNames(), [])
    }

    /// The zone already holds the first edit, but its push hasn't finished, so
    /// nothing says so yet. Undoing the edit makes the chore match the baseline
    /// again, and a merge now would bring the first edit back.
    func testUndoingAnEditWhoseUploadIsStillRunningIsKept() async throws {
        let dishes = task("Dishes")
        let data = try await makeStore(with: dishes)
        let upload = database.holdNextSave()
        let fetch = database.holdNextFetch(.request)

        let pull = Task { await data.pullFromCloudKit() }
        await fulfillment(of: [fetch.reached], timeout: 10)
        var renamed = dishes
        renamed.name = "Wash dishes"
        let edit = await expectToFinish("renamed") { await data.updateTask(renamed) }
        await fulfillment(of: [upload.reached], timeout: 10)
        let undo = await expectToFinish("renamed back") { await data.updateTask(dishes) }
        XCTAssertEqual(zoneTaskNames(), ["Wash dishes"])

        let finishedEarly = expectation(description: "merged while the upload was running")
        finishedEarly.isInverted = true
        let finished = Task {
            let pulled = await pull.value
            finishedEarly.fulfill()
            return pulled
        }
        fetch.release()
        await fulfillment(of: [finishedEarly], timeout: 0.5)
        upload.release()
        await edit.value
        await undo.value
        let pulled = await finished.value
        await data.waitForCloudPushes()

        XCTAssertTrue(pulled)
        XCTAssertEqual(data.tasks.map(\.name), ["Dishes"])
        XCTAssertEqual(zoneTaskNames(), ["Dishes"])
    }

    /// Every fetch is outdated by another edit, so the last one holds the lock.
    func testAPullEndsWhileEditsKeepLanding() async throws {
        let dishes = task("Dishes")
        let data = try await makeStore(with: dishes)
        let fetchesBefore = database.fetchCount
        let fetches = (1...4).map { _ in database.holdNextFetch() }

        let pull = Task { await data.pullFromCloudKit() }
        for (number, fetch) in fetches.dropLast().enumerated() {
            await fulfillment(of: [fetch.reached], timeout: 10)
            let edit = await expectToFinish("edit \(number)") {
                var renamed = dishes
                renamed.name = "Dishes \(number)"
                await data.updateTask(renamed)
                await data.waitForCloudPushes()
            }
            fetch.release()
            await edit.value
        }
        await fulfillment(of: [fetches[3].reached], timeout: 10)
        let tap = Task { await data.completeTask(dishes) }
        fetches[3].release()
        let pulled = await pull.value
        await tap.value
        await data.waitForCloudPushes()

        XCTAssertTrue(pulled)
        XCTAssertEqual(database.fetchCount, fetchesBefore + 4)
        XCTAssertEqual(data.tasks.map(\.name), ["Dishes 2"])
        XCTAssertEqual(zoneTaskNames(), ["Dishes 2"])
        XCTAssertEqual(data.completions.map(\.taskId), [dishes.id])
    }

    func testSwitchingHomesDuringTheFetchKeepsThemApart() async throws {
        let first = sharedHome("First"), second = sharedHome("Second")
        let data = try await makeStore([first, second])
        await data.addCustomTask(task("Dishes"))
        await data.waitForCloudPushes()
        let laundry = task("Laundry")
        let done = TestFixtures.completion(taskId: laundry.id, profileId: UUID(), householdId: first.id)
        let zone = CKRecordZone.ID(zoneName: first.zoneName)
        database.base.stored[RecordType.task]?.append(laundry.toCKRecord(zoneID: zone))
        database.base.stored[RecordType.completion, default: []].append(done.toCKRecord(zoneID: zone))

        let fetch = database.holdNextFetch()
        // The switch asks for a pull of the second home, which follows. Held,
        // so it can't clean up a wrong merge before the checks below.
        let followUp = database.holdNextFetch()
        let pull = Task { await data.pullFromCloudKit() }
        await fulfillment(of: [fetch.reached], timeout: 10)
        let switching = await expectToFinish("switched") { await data.switchHousehold(to: second.id) }
        fetch.release()
        await switching.value
        let pulled = await pull.value
        await fulfillment(of: [followUp.reached], timeout: 10)

        XCTAssertTrue(pulled)
        XCTAssertEqual(data.activeHouseholdId, second.id)
        XCTAssertTrue(data.tasks.isEmpty)
        XCTAssertTrue(data.completions.isEmpty)
        let saved = await data.store.loadTasks(for: second.id, mirror: .privateOnly)
        XCTAssertTrue(saved.isEmpty)
        followUp.release()
        await data.reloads.waitUntilIdle()

        await data.switchHousehold(to: first.id)
        XCTAssertEqual(data.tasks.map(\.name).sorted(), ["Dishes", "Laundry"], "The dropped fetch lost nothing")
        XCTAssertEqual(data.completions.map(\.id), [done.id])
    }

    /// Neither the chores nor the error of a zone this device left apply to
    /// the private copy it kept.
    func testAHomeMadePrivateDuringAFailingFetchRecordsNoProblem() async throws {
        let joined = Household.newJoined(name: "Friends", members: [], zoneName: "zone", ownerUserRecordName: "_owner")
        let data = try await makeStore([joined])
        await data.addCustomTask(task("Dishes"))
        await data.waitForCloudPushes()

        let pulled = await pull(data, holding: .request) {
            await data.keepPrivateCopy(of: joined.id)
            self.database.base.zoneError = CKError(.zoneNotFound)
        }

        XCTAssertTrue(pulled)
        XCTAssertFalse(data.activeHousehold.isCloudBacked)
        XCTAssertEqual(data.tasks.map(\.name), ["Dishes"])
        XCTAssertTrue(data.lostAccessHouseholdIDs.isEmpty)
        XCTAssertTrue(data.cloudSyncProblems.isEmpty)
    }

    func testAFailedFetchOfTheOpenHomeIsStillReported() async throws {
        let data = try await makeStore(with: task("Dishes"))

        let pulled = await pull(data, holding: .request) { self.database.base.zoneError = CKError(.networkFailure) }

        XCTAssertFalse(pulled)
        XCTAssertEqual(data.cloudSyncProblems[data.activeHouseholdId], .unreachable)
    }
}

/// A `FakeRecordDatabase` whose fetches and saves can be held open. Fetches
/// return only the asked-for zone's records.
private final class GatedRecordDatabase: CloudKitRecordDatabase, @unchecked Sendable {
    /// Where a fetch is held: before the server reads the zone, or after, with
    /// the response still on its way.
    enum Stage { case request, read }

    /// One held request. It waits until released, even if that came first.
    @MainActor
    final class Hold {
        let reached: XCTestExpectation
        private let gate = AsyncStream<Void>.makeStream()

        init(_ description: String) { reached = XCTestExpectation(description: description) }

        func release() { gate.continuation.finish() }

        fileprivate func wait() async {
            reached.fulfill()
            for await _ in gate.stream {}
        }
    }

    let base = FakeRecordDatabase()
    @MainActor private(set) var fetchCount = 0
    @MainActor private var fetchHolds: [(stage: Stage, hold: Hold)] = []
    @MainActor private var saveHolds: [Hold] = []

    init() { base.persistSavesToStored = true }

    @MainActor
    func holdNextFetch(_ stage: Stage = .read) -> Hold {
        let hold = Hold("fetch held")
        fetchHolds.append((stage, hold))
        return hold
    }

    /// Holds the next save's response; the records are already stored.
    @MainActor
    func holdNextSave() -> Hold {
        let hold = Hold("save held")
        saveHolds.append(hold)
        return hold
    }

    func zoneChanges(in zoneID: CKRecordZone.ID, since token: Data?) async throws -> CloudKitZoneChanges {
        let held = await startFetch()
        if let held, held.stage == .request { await held.hold.wait() }
        var changes = try await base.zoneChanges(in: zoneID, since: token)
        changes.changed.removeAll { $0.recordID.zoneID.zoneName != zoneID.zoneName }
        if let held, held.stage == .read { await held.hold.wait() }
        return changes
    }

    @MainActor
    private func startFetch() -> (stage: Stage, hold: Hold)? {
        fetchCount += 1
        return fetchHolds.isEmpty ? nil : fetchHolds.removeFirst()
    }

    @MainActor
    private func nextSaveHold() -> Hold? { saveHolds.isEmpty ? nil : saveHolds.removeFirst() }

    func modifyRecords(
        saving recordsToSave: [CKRecord],
        deleting recordIDsToDelete: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> (
        saveResults: [CKRecord.ID: Result<CKRecord, any Error>],
        deleteResults: [CKRecord.ID: Result<Void, any Error>]
    ) {
        let results = try await base.modifyRecords(
            saving: recordsToSave, deleting: recordIDsToDelete, savePolicy: savePolicy, atomically: atomically
        )
        await nextSaveHold()?.wait()
        return results
    }

    func record(for recordID: CKRecord.ID) async throws -> CKRecord { try await base.record(for: recordID) }

    func allRecordZones() async throws -> [CKRecordZone] { try await base.allRecordZones() }

    func deleteRecordZone(withID zoneID: CKRecordZone.ID) async throws -> CKRecordZone.ID {
        try await base.deleteRecordZone(withID: zoneID)
    }
}
