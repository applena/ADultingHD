import CloudKit
import XCTest
@testable import ADultingHD

/// The push queue on its own, plus end-to-end persistence/retry checks with `DataStore`.
@MainActor
final class HouseholdSyncCoordinatorTests: XCTestCase {
    private var root: URL!
    private var store: TaskStore!
    private var database: FakeRecordDatabase!
    private var coordinator: HouseholdSyncCoordinator!
    private var household: Household!
    private var results: [Bool] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let cleanupRoot = root!
        addTeardownBlock { try? FileManager.default.removeItem(at: cleanupRoot) }
        store = TaskStore(directory: root)
        database = FakeRecordDatabase()
        coordinator = HouseholdSyncCoordinator(
            ckSync: CloudKitSync(owned: database, joined: FakeRecordDatabase()),
            store: store
        )
        coordinator.onPushFinished = { [weak self] failed in self?.results.append(failed) }
        household = Household.newLocal(name: "Shared", members: [])
        household.shareRecordName = "cloudkit.share"
    }

    private func task(_ name: String, supplies: [String] = []) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: supplies, isActive: true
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

    private func seedEmptyBaseline(profile: UserProfile) async {
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [], completionIDs: [], profile: profile, supplyStock: [:]
        )
    }

    private func makeSharedDataStore(
        directory: URL,
        owned: FakeRecordDatabase,
        offline: Bool = false
    ) async throws -> DataStore {
        let files = TaskStore(directory: directory)
        let defaults = TestFixtures.defaults
        let sharingWasEnabled = defaults.bool(forKey: PrefKey.householdSharingEnabled)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        addTeardownBlock { defaults.set(sharingWasEnabled, forKey: PrefKey.householdSharingEnabled) }

        if await files.loadHouseholdIndex() == nil {
            let setup = DataStore.isolated(store: files)
            await setup.load()
            let loadedIndex = await files.loadHouseholdIndex()
            var index = try XCTUnwrap(loadedIndex)
            index.households[0].shareRecordName = "cloudkit.share"
            await files.saveHouseholdIndex(index)
        }

        let ckSync = offline
            ? CloudKitSync.makeOfflineFixture()
            : CloudKitSync(owned: owned, joined: FakeRecordDatabase())
        let data = DataStore.isolated(store: files, ckSync: ckSync)
        await data.load()
        return data
    }

    func testOnlyWhatChangedSinceTheLastPushIsSent() async {
        let profile = UserProfile()
        await seedEmptyBaseline(profile: profile)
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
        await seedEmptyBaseline(profile: profile)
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
        await seedEmptyBaseline(profile: profile)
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
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [gone], completionIDs: [], profile: profile,
            supplyStock: ["Soap": .low]
        )
        await coordinator.recordPull(
            into: household.id, remotelyDeleted: [gone.id], tasks: [pulled], completionIDs: [],
            supplyStock: ["Soap": .out]
        )

        coordinator.enqueue(snapshot(tasks: [pulled], profile: profile, supplyStock: ["Soap": .out]))
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.isEmpty, "Nothing differs from what the zone holds")

        await coordinator.forgetMirror(of: household.id)
        let forgottenState = await store.loadCloudSyncState(for: household.id)
        XCTAssertNil(forgottenState.baseline)
        XCTAssertTrue(forgottenState.pendingFullPush)

        // A fresh coordinator loading that disk state must still send the full push.
        let relaunched = HouseholdSyncCoordinator(
            ckSync: CloudKitSync(owned: database, joined: FakeRecordDatabase()),
            store: store
        )
        _ = await relaunched.syncState(for: household.id)
        relaunched.enqueue(snapshot(tasks: [pulled], profile: profile))
        await relaunched.waitForPushes()
        XCTAssertFalse(database.requests.isEmpty, "A forgotten mirror sends everything again")
        let afterPush = await store.loadCloudSyncState(for: household.id)
        XCTAssertNotNil(afterPush.baseline)
        XCTAssertFalse(afterPush.pendingFullPush)
    }

    func testNoBaselineHoldsContentPushesUntilFirstPullRecordsOne() async {
        let profile = UserProfile()
        let dishes = task("Dishes", supplies: ["Soap"])
        var completion = TestFixtures.completion(taskId: dishes.id)
        completion.householdId = household.id
        let gone = UUID()
        await coordinator.queueDeletion(of: [gone], in: household.id)

        coordinator.enqueue(snapshot(
            tasks: [dishes], completions: [completion], profile: profile, supplyStock: ["Soap": .low]
        ))
        await coordinator.waitForPushes()

        XCTAssertEqual(database.requests, [.init(saved: [], deleted: [gone.uuidString])])
        XCTAssertTrue(database.savedRecords.isEmpty)

        await coordinator.recordPull(
            into: household.id, remotelyDeleted: [], tasks: [dishes], completionIDs: [completion.id],
            supplyStock: ["Soap": .low]
        )
        database.reset()
        var renamed = dishes
        renamed.name = "Wash dishes"
        coordinator.enqueue(snapshot(
            tasks: [renamed], completions: [completion], profile: profile, supplyStock: ["Soap": .low]
        ))
        await coordinator.waitForPushes()

        let savedTasks = database.savedRecords.filter { $0.recordType == RecordType.task }
        XCTAssertEqual(savedTasks.map(\.recordID.recordName), [dishes.id.uuidString])
        XCTAssertTrue(database.savedRecords.filter { $0.recordType == RecordType.completion }.isEmpty)
        XCTAssertTrue(database.savedRecords.filter { $0.recordType == RecordType.supplyStock }.isEmpty)
    }

    func testChangingOnlyLocalOnlyFieldsDoesNotSendTask() async {
        let profile = UserProfile()
        let dishes = task("Dishes")
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [dishes], completionIDs: [], profile: profile, supplyStock: [:]
        )

        var localOnlyEdit = dishes
        localOnlyEdit.createdAt = TestFixtures.date(2020, 1, 1)
        localOnlyEdit.scheduledOverrideDate = TestFixtures.date(2026, 12, 31)
        localOnlyEdit.templateID = "catalog:Dishes"
        localOnlyEdit.createdBy = UUID()

        coordinator.enqueue(snapshot(tasks: [localOnlyEdit], profile: profile))
        await coordinator.waitForPushes()

        XCTAssertTrue(database.requests.isEmpty)
    }

    func testSucceededPushForAnotherTaskDoesNotClearUnsentChangesWarning() async {
        let profile = UserProfile()
        await seedEmptyBaseline(profile: profile)
        let first = task("Dishes")
        let second = task("Laundry")
        database.rejectedRecordNames = [first.id.uuidString]

        coordinator.enqueue(snapshot(tasks: [first], profile: profile))
        coordinator.enqueue(snapshot(tasks: [first, second], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertEqual(results, [true, true])

        database.rejectedRecordNames = []
        coordinator.enqueue(snapshot(tasks: [first, second], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertEqual(results, [true, true, false])
    }

    func testLegacyCloudStateWithoutBaselineLoadsPendingDeletionsAndSeenIDs() async throws {
        let seenID = UUID()
        let pendingDeleteID = UUID()
        let folder = root.appendingPathComponent("households/\(household.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacyJSON = Data(
            #"{"seenRecordIDs":["\#(seenID.uuidString)"],"pendingDeletions":["\#(pendingDeleteID.uuidString)"]}"#.utf8
        )
        try legacyJSON.write(to: folder.appendingPathComponent("cloud_state.json"))

        let loaded = await coordinator.syncState(for: household.id)
        XCTAssertEqual(loaded.seenRecordIDs, [seenID])
        XCTAssertEqual(loaded.pendingDeletions, [pendingDeleteID])
        XCTAssertNil(loaded.baseline)
        XCTAssertFalse(loaded.pendingFullPush)

        coordinator.enqueue(snapshot(tasks: [task("Dishes")], profile: UserProfile()))
        await coordinator.waitForPushes()
        XCTAssertEqual(database.requests, [.init(saved: [], deleted: [pendingDeleteID.uuidString])])
    }

    func testFailedTaskAndSupplyEditSurvivePullAndAreRetriedByIt() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let data = try await makeSharedDataStore(directory: root, owned: owned)
        await data.pullFromCloudKit()

        var dishes = task("Dishes", supplies: ["Soap"])
        await data.addCustomTask(dishes)
        await data.setSupplyStock("Soap", stock: .inStock)
        await data.waitForCloudPushes()
        let zone = CKRecordZone.ID(zoneName: data.activeHousehold.zoneName)
        let soapRecordName = SupplyStockRecord.recordID(for: "Soap", zoneID: zone).recordName

        owned.reset()
        owned.rejectedRecordNames = [dishes.id.uuidString, soapRecordName]
        dishes.name = "Wash dishes"
        await data.updateTask(dishes)
        await data.setSupplyStock("Soap", stock: .out)
        await data.waitForCloudPushes()
        XCTAssertEqual(data.cloudSyncProblem, .unsentChanges)
        XCTAssertEqual(data.tasks.first?.name, "Wash dishes")
        XCTAssertEqual(data.supplyStock["Soap"], .out)

        owned.rejectedRecordNames = []
        owned.reset()
        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        XCTAssertEqual(data.tasks.first?.name, "Wash dishes")
        XCTAssertEqual(data.supplyStock["Soap"], .out)
        XCTAssertNil(data.cloudSyncProblem)
        XCTAssertTrue(owned.savedRecords.contains { $0.recordID.recordName == dishes.id.uuidString })
        XCTAssertTrue(owned.savedRecords.contains { $0.recordID.recordName == soapRecordName })
    }

    func testPartialRetryFailureDuringPullKeepsUnsentLocalEditsAndWarning() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let data = try await makeSharedDataStore(directory: root, owned: owned)
        await data.pullFromCloudKit()

        var dishes = task("Dishes", supplies: ["Soap"])
        await data.addCustomTask(dishes)
        await data.setSupplyStock("Soap", stock: .inStock)
        await data.waitForCloudPushes()
        let zone = CKRecordZone.ID(zoneName: data.activeHousehold.zoneName)
        let soapRecordName = SupplyStockRecord.recordID(for: "Soap", zoneID: zone).recordName

        // Fail both edits first.
        owned.rejectedRecordNames = [dishes.id.uuidString, soapRecordName]
        dishes.name = "Wash dishes"
        await data.updateTask(dishes)
        await data.setSupplyStock("Soap", stock: .out)
        await data.waitForCloudPushes()
        XCTAssertEqual(data.cloudSyncProblem, .unsentChanges)

        // Retry succeeds for task, still fails for Soap.
        owned.rejectedRecordNames = [soapRecordName]
        owned.reset()
        let pulledAfterSupplyFail = await data.pullFromCloudKit()
        XCTAssertTrue(pulledAfterSupplyFail)
        XCTAssertEqual(data.tasks.first?.name, "Wash dishes")
        XCTAssertEqual(data.supplyStock["Soap"], .out)
        XCTAssertEqual(data.cloudSyncProblem, .unsentChanges)
        let stateAfterSupplyFail = await data.cloudSync.syncState(for: data.activeHouseholdId)
        XCTAssertEqual(stateAfterSupplyFail.baseline?.supplyStock["Soap"], .inStock)

        // Now fail a new task edit while Soap succeeds.
        owned.rejectedRecordNames = [dishes.id.uuidString]
        dishes.name = "Scrub dishes"
        await data.updateTask(dishes)
        await data.waitForCloudPushes()
        let pulledAfterTaskFail = await data.pullFromCloudKit()
        XCTAssertTrue(pulledAfterTaskFail)
        XCTAssertEqual(data.tasks.first?.name, "Scrub dishes")
        XCTAssertEqual(data.supplyStock["Soap"], .out)
        XCTAssertEqual(data.cloudSyncProblem, .unsentChanges)
        let stateAfterTaskFail = await data.cloudSync.syncState(for: data.activeHouseholdId)
        XCTAssertEqual(stateAfterTaskFail.baseline?.supplyStock["Soap"], .out)
        XCTAssertNotEqual(stateAfterTaskFail.baseline?.tasks[dishes.id.uuidString], CloudMirror.fingerprint(of: dishes))
    }

    func testEditMadeWhileCloudKitUnavailableIsSentAfterRelaunch() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let initial = try await makeSharedDataStore(directory: root, owned: owned)
        await initial.pullFromCloudKit()

        var dishes = task("Dishes", supplies: ["Soap"])
        await initial.addCustomTask(dishes)
        await initial.setSupplyStock("Soap", stock: .inStock)
        await initial.waitForCloudPushes()

        let offline = try await makeSharedDataStore(directory: root, owned: owned, offline: true)
        dishes.name = "Wash dishes"
        await offline.updateTask(dishes)
        await offline.setSupplyStock("Soap", stock: .low)
        await offline.waitForCloudPushes()

        owned.reset()
        let relaunched = try await makeSharedDataStore(directory: root, owned: owned)
        let pulledAfterRelaunch = await relaunched.pullFromCloudKit()
        XCTAssertTrue(pulledAfterRelaunch)

        let zone = CKRecordZone.ID(zoneName: relaunched.activeHousehold.zoneName)
        let soapRecordName = SupplyStockRecord.recordID(for: "Soap", zoneID: zone).recordName
        XCTAssertEqual(relaunched.tasks.first?.name, "Wash dishes")
        XCTAssertEqual(relaunched.supplyStock["Soap"], .low)
        XCTAssertNil(relaunched.cloudSyncProblem)
        XCTAssertEqual(
            owned.savedRecords.first { $0.recordID.recordName == dishes.id.uuidString }?["name"] as? String,
            "Wash dishes"
        )
        XCTAssertTrue(owned.savedRecords.contains { $0.recordID.recordName == soapRecordName })
    }

    func testRelaunchCompletingOneChoreBeforeFirstPullSendsNoUnrelatedRecords() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let initial = try await makeSharedDataStore(directory: root, owned: owned)
        await initial.pullFromCloudKit()

        let dishes = task("Dishes", supplies: ["Soap"])
        let laundry = task("Laundry")
        await initial.addCustomTask(dishes)
        await initial.addCustomTask(laundry)
        await initial.setSupplyStock("Soap", stock: .inStock)
        await initial.completeTask(dishes)
        await initial.waitForCloudPushes()
        let priorCompletionID = try XCTUnwrap(initial.completions.first?.id.uuidString)

        owned.reset()
        let relaunched = try await makeSharedDataStore(directory: root, owned: owned)
        await relaunched.completeTask(laundry)
        await relaunched.waitForCloudPushes()

        let savedTasks = owned.savedRecords.filter { $0.recordType == RecordType.task }.map(\.recordID.recordName)
        let savedCompletions = owned.savedRecords.filter { $0.recordType == RecordType.completion }.map(\.recordID.recordName)
        let savedStock = owned.savedRecords.filter { $0.recordType == RecordType.supplyStock }
        XCTAssertEqual(savedTasks, [laundry.id.uuidString])
        XCTAssertEqual(savedCompletions.count, 1)
        XCTAssertNotEqual(savedCompletions.first, priorCompletionID)
        XCTAssertTrue(savedStock.isEmpty)
    }
}
