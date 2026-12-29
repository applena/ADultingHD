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
        coordinator.onPushFinished = { [weak self] _, failed in self?.results.append(failed) }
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

    /// Everything beside the rejected chore landed, so only that chore is
    /// still unsent.
    func testARejectedChoreIsTheOnlyRecordSentAgain() async {
        let profile = UserProfile()
        await coordinator.forgetMirror(of: household.id)
        let dishes = task("Dishes", supplies: ["Soap"]), laundry = task("Laundry"), vacuum = task("Vacuum")
        let done = TestFixtures.completion(taskId: dishes.id, profileId: profile.id, householdId: household.id)
        let save = snapshot(
            tasks: [dishes, laundry, vacuum], completions: [done], profile: profile, supplyStock: ["Soap": .low]
        )
        database.rejectedRecordNames = [laundry.id.uuidString]

        coordinator.enqueue(save)
        await coordinator.waitForPushes()

        XCTAssertEqual(results, [true])
        XCTAssertEqual(database.savedRecords.count, 5, "Two chores, the completion, the profile and the supply")
        let state = await store.loadCloudSyncState(for: household.id)
        XCTAssertEqual(state.baseline?.tasks.keys.sorted(), [dishes.id.uuidString, vacuum.id.uuidString].sorted())

        database.reset()
        coordinator.enqueue(save)
        await coordinator.waitForPushes()
        XCTAssertEqual(Set(database.requests.flatMap(\.saved)), [laundry.id.uuidString])

        database.rejectedRecordNames = []
        database.reset()
        coordinator.enqueue(save)
        await coordinator.waitForPushes()
        XCTAssertEqual(database.requests, [.init(saved: [laundry.id.uuidString], deleted: [])])
        XCTAssertEqual(results, [true, true, false])
    }

    /// Made personal, shared and made personal again while the first deletion
    /// is on its way: the push still queued for the save in between must not
    /// put the records back once that deletion lands.
    func testAPushQueuedBeforeADeletionDoesNotRestoreTheRecords() async {
        let profile = UserProfile()
        let journal = task("Journal", supplies: ["Pens"])
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [journal], completionIDs: [], profile: profile, supplyStock: ["Pens": .low]
        )
        await coordinator.queueDeletion(of: [journal.id], in: household.id)
        await coordinator.queueSupplyDeletion(of: ["Pens"], in: household.id)
        let coordinator: HouseholdSyncCoordinator = coordinator, householdID = household.id
        let between = snapshot(tasks: [journal], profile: profile, supplyStock: ["Pens": .low])
        let deleting = expectation(description: "first deletion in flight")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        database.whileDeleting = {
            deleting.fulfill()
            for await _ in gate.stream {}
        }

        coordinator.enqueue(snapshot(profile: profile))
        await fulfillment(of: [deleting], timeout: 5)
        database.whileDeleting = nil
        await coordinator.cancelDeletion(of: journal.id, in: householdID)
        await coordinator.cancelSupplyDeletion(of: ["Pens"], in: householdID)
        coordinator.enqueue(between)
        await coordinator.queueDeletion(of: [journal.id], in: householdID)
        await coordinator.queueSupplyDeletion(of: ["Pens"], in: householdID)
        gate.continuation.finish()
        await coordinator.waitForPushes()
        coordinator.enqueue(snapshot(profile: profile))
        await coordinator.waitForPushes()

        XCTAssertTrue(database.savedRecords.isEmpty)
        let state = await coordinator.syncState(for: householdID)
        XCTAssertEqual(state.baseline?.tasks, [:])
        XCTAssertEqual(state.baseline?.supplyStock, [:])
        XCTAssertTrue(state.pendingDeletions.isEmpty)
        XCTAssertTrue(state.pendingSupplyDeletions.isEmpty)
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
        XCTAssertFalse(database.requests.isEmpty, "A forgotten baseline sends everything again")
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
        XCTAssertEqual(database.savedRecords.map(\.recordID.recordName), [second.id.uuidString])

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
        XCTAssertEqual(data.cloudSyncProblems[data.activeHouseholdId], .unsentChanges)
        XCTAssertEqual(data.tasks.first?.name, "Wash dishes")
        XCTAssertEqual(data.supplyStock["Soap"], .out)

        owned.rejectedRecordNames = []
        owned.reset()
        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        XCTAssertEqual(data.tasks.first?.name, "Wash dishes")
        XCTAssertEqual(data.supplyStock["Soap"], .out)
        XCTAssertNil(data.cloudSyncProblems[data.activeHouseholdId])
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
        XCTAssertEqual(data.cloudSyncProblems[data.activeHouseholdId], .unsentChanges)

        // Retry succeeds for task, still fails for Soap.
        owned.rejectedRecordNames = [soapRecordName]
        owned.reset()
        let pulledAfterSupplyFail = await data.pullFromCloudKit()
        XCTAssertTrue(pulledAfterSupplyFail)
        XCTAssertEqual(data.tasks.first?.name, "Wash dishes")
        XCTAssertEqual(data.supplyStock["Soap"], .out)
        XCTAssertEqual(data.cloudSyncProblems[data.activeHouseholdId], .unsentChanges)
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
        XCTAssertEqual(data.cloudSyncProblems[data.activeHouseholdId], .unsentChanges)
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
        XCTAssertNil(relaunched.cloudSyncProblems[relaunched.activeHouseholdId])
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

    func testEditWhileBaselineIsMissingSurvivesFirstPull() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let initial = try await makeSharedDataStore(directory: root, owned: owned)
        await initial.pullFromCloudKit()

        var dishes = task("Dishes", supplies: ["Soap"])
        var laundry = task("Laundry")
        await initial.addCustomTask(dishes)
        await initial.addCustomTask(laundry)
        await initial.setSupplyStock("Soap", stock: .inStock)
        await initial.waitForCloudPushes()

        // Simulate upgrade: strip the persisted baseline so the next launch starts without one.
        let householdID = initial.activeHouseholdId
        let zone = CKRecordZone.ID(zoneName: initial.activeHousehold.zoneName)
        await initial.cloudSync.updateSyncState(for: householdID) { $0.baseline = nil }
        laundry.name = "Fold laundry"
        owned.stored[RecordType.task] = [
            dishes.toCKRecord(zoneID: zone),
            laundry.toCKRecord(zoneID: zone),
        ]
        owned.stored[RecordType.supplyStock] = [
            SupplyStockRecord.record(supply: "Soap", stock: .inStock, zoneID: zone),
        ]

        // Offline edits on the new build while baseline is still nil.
        let offline = try await makeSharedDataStore(directory: root, owned: owned, offline: true)
        dishes.name = "Wash dishes"
        await offline.updateTask(dishes)
        await offline.setSupplyStock("Soap", stock: .out)
        await offline.waitForCloudPushes()

        // First pull on relaunch must keep the explicit local edits while taking housemate's edit.
        owned.reset()
        let relaunched = try await makeSharedDataStore(directory: root, owned: owned)
        let pulled = await relaunched.pullFromCloudKit()
        XCTAssertTrue(pulled)
        await relaunched.waitForCloudPushes()

        XCTAssertEqual(relaunched.tasks.first { $0.id == dishes.id }?.name, "Wash dishes")
        XCTAssertEqual(relaunched.tasks.first { $0.id == laundry.id }?.name, "Fold laundry")
        XCTAssertEqual(relaunched.supplyStock["Soap"], .out)
        let savedTaskNames = Dictionary(
            uniqueKeysWithValues: owned.savedRecords
                .filter { $0.recordType == RecordType.task }
                .compactMap { r in (r["name"] as? String).map { (r.recordID.recordName, $0) } }
        )
        XCTAssertEqual(savedTaskNames[dishes.id.uuidString], "Wash dishes")
        XCTAssertNil(savedTaskNames[laundry.id.uuidString])
        let soapRecordName = SupplyStockRecord.recordID(for: "Soap", zoneID: zone).recordName
        XCTAssertTrue(owned.savedRecords.contains { $0.recordID.recordName == soapRecordName })
        let state = await relaunched.cloudSync.syncState(for: householdID)
        XCTAssertTrue(state.pendingEditTaskIDs.isEmpty)
        XCTAssertTrue(state.pendingEditSupplyNames.isEmpty)
    }

    func testFailedOlderPushDoesNotHideANewerSaveOfTheSameValue() async throws {
        let scripted = ScriptedRecordDatabase()
        let localCoordinator = HouseholdSyncCoordinator(
            ckSync: CloudKitSync(owned: scripted, joined: FakeRecordDatabase()),
            store: store
        )
        let profile = UserProfile()
        var dishes = task("A")
        await localCoordinator.recordShareSnapshot(
            of: household.id, tasks: [dishes], completionIDs: [], profile: profile, supplyStock: [:]
        )

        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let started = expectation(description: "first B push started")
        await scripted.setHandler { records, _ in
            if records.first?["name"] as? String == "B", await scripted.takeFirstB() {
                started.fulfill()
                for await _ in gate.stream {}
                return .failSaves
            }
            return .succeed
        }

        // Queue B (will pause in flight and fail), then C, then B again.
        dishes.name = "B"
        localCoordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await fulfillment(of: [started], timeout: 5)

        dishes.name = "C"
        localCoordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        dishes.name = "B"
        localCoordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        gate.continuation.finish()
        await localCoordinator.waitForPushes()

        // Verify the newer B push actually succeeded before clearing, then edit back to A.
        let savedBeforeReset = await scripted.savedTaskNames
        XCTAssertEqual(savedBeforeReset.last, "B")
        await scripted.resetSaved()
        dishes.name = "A"
        localCoordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await localCoordinator.waitForPushes()

        let savedNames = await scripted.savedTaskNames
        XCTAssertEqual(savedNames, ["A"])
    }

    func testAuthoritativePullPrunesDeletedSupplyFromBaseline() async {
        let profile = UserProfile()
        let dishes = task("Dishes", supplies: ["Soap"])
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [dishes], completionIDs: [], profile: profile,
            supplyStock: ["Soap": .low, "Sponges": .inStock]
        )

        await coordinator.recordPull(
            into: household.id,
            remotelyDeleted: [],
            tasks: [dishes],
            completionIDs: [],
            supplyStock: ["Sponges": .inStock],
            authoritativeStock: true
        )
        let state = await coordinator.syncState(for: household.id)
        XCTAssertNil(state.baseline?.supplyStock["Soap"])
        XCTAssertEqual(state.baseline?.supplyStock["Sponges"], .inStock)

        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile, supplyStock: ["Soap": .low, "Sponges": .inStock]))
        await coordinator.waitForPushes()
        let savedSupplies = database.savedRecords.compactMap(SupplyStockRecord.decode)
        XCTAssertEqual(savedSupplies.map(\.supply), ["Soap"])
        XCTAssertEqual(savedSupplies.map(\.stock), [.low])
    }

    func testAuthoritativePullKeepsStillSharedSupplyBaselineToAvoidRecreatingDeletedRecord() async {
        let profile = UserProfile()
        let dishes = task("Dishes", supplies: ["Soap"])
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [dishes], completionIDs: [], profile: profile,
            supplyStock: ["Soap": .low]
        )

        await coordinator.recordPull(
            into: household.id,
            remotelyDeleted: [],
            tasks: [dishes],
            completionIDs: [],
            supplyStock: [:],
            authoritativeStock: true,
            sharedSupplies: ["Soap"]
        )
        let state = await coordinator.syncState(for: household.id)
        XCTAssertEqual(state.baseline?.supplyStock["Soap"], .low)

        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile, supplyStock: ["Soap": .low]))
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.isEmpty)
    }

    func testPullWithNewerFetchedCompletionDoesNotReuploadTaskRecord() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let data = try await makeSharedDataStore(directory: root, owned: owned)
        await data.pullFromCloudKit()

        var dishes = task("Dishes")
        dishes.lastCompleted = TestFixtures.date(2026, 1, 1)
        await data.addCustomTask(dishes)
        await data.waitForCloudPushes()

        let zone = CKRecordZone.ID(zoneName: data.activeHousehold.zoneName)
        let housemateDone = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: TestFixtures.date(2026, 1, 2),
            profileId: UUID(), householdId: data.activeHouseholdId
        )
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zone)]
        owned.stored[RecordType.completion] = [housemateDone.toCKRecord(zoneID: zone)]
        owned.reset()

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        await data.waitForCloudPushes()

        XCTAssertEqual(data.tasks.first?.lastCompleted, housemateDone.completedAt)
        XCTAssertTrue(owned.savedRecords.filter { $0.recordType == RecordType.task }.isEmpty)
    }

    func testSuccessfulContentPushDoesNotClearWarningWhileDeletionIsPending() async {
        let scripted = ScriptedRecordDatabase()
        let localCoordinator = HouseholdSyncCoordinator(
            ckSync: CloudKitSync(owned: scripted, joined: FakeRecordDatabase()),
            store: store
        )
        var pushResults: [Bool] = []
        localCoordinator.onPushFinished = { pushResults.append($1) }
        let profile = UserProfile()
        await localCoordinator.recordShareSnapshot(
            of: household.id, tasks: [], completionIDs: [], profile: profile, supplyStock: [:]
        )

        let gone = UUID()
        await localCoordinator.queueDeletion(of: [gone], in: household.id)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let deleteStarted = expectation(description: "deletion push started")
        await scripted.setHandler { _, deletions in
            guard !deletions.isEmpty else { return .succeed }
            if await scripted.takeFirstDeleteFailure() {
                deleteStarted.fulfill()
                for await _ in gate.stream {}
            }
            return .failDeletes
        }

        // Both pushes fail to delete `gone`; the second one saves `dishes`.
        let dishes = task("Dishes")
        localCoordinator.enqueue(snapshot(profile: profile))
        await fulfillment(of: [deleteStarted], timeout: 5)
        localCoordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        gate.continuation.finish()
        await localCoordinator.waitForPushes()

        XCTAssertEqual(pushResults, [true, true])
        let savedBeforeRetry = await scripted.savedTaskNames
        XCTAssertEqual(savedBeforeRetry, ["Dishes"])
        let stateBeforeRetry = await store.loadCloudSyncState(for: household.id)
        XCTAssertEqual(stateBeforeRetry.pendingDeletions, [gone])

        await scripted.setHandler { _, _ in .succeed }
        localCoordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await localCoordinator.waitForPushes()
        XCTAssertEqual(pushResults.last, false)
        let succeededDeletes = await scripted.succeededDeletedRecordNames
        XCTAssertEqual(succeededDeletes, [gone.uuidString])
        let persisted = await store.loadCloudSyncState(for: household.id)
        XCTAssertTrue(persisted.pendingDeletions.isEmpty)
    }

    func testDeletingOnlyFailedTaskAfterRestoreClearsPendingFullPush() async {
        let profile = UserProfile()
        let dishes = task("Dishes")
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [dishes], completionIDs: [], profile: profile, supplyStock: [:]
        )
        await coordinator.forgetMirror(of: household.id)

        // Profile succeeds while the only task fails.
        database.rejectedRecordNames = [dishes.id.uuidString]
        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await coordinator.waitForPushes()
        let midState = await coordinator.syncState(for: household.id)
        XCTAssertNotNil(midState.baseline?.profileFingerprint)
        XCTAssertTrue(midState.pendingFullPush)

        // User deletes the failed task; deletion-only push succeeds and clears pendingFullPush.
        database.rejectedRecordNames = []
        await coordinator.queueDeletion(of: [dishes.id], in: household.id)
        coordinator.enqueue(snapshot(tasks: [], profile: profile))
        await coordinator.waitForPushes()

        let finalState = await coordinator.syncState(for: household.id)
        XCTAssertFalse(finalState.pendingFullPush)
        let unsent = await coordinator.unsentChanges(for: household.id, tasks: [], supplyStock: [:])
        let hasWork = await coordinator.hasUnsentSyncWork(
            for: household.id, unsent: unsent, completions: [], profile: profile
        )
        XCTAssertFalse(hasWork)
    }

    func testPullSeedsTaskBaselineFromFetchedRecordNotMergedLocalCompletion() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let data = try await makeSharedDataStore(directory: root, owned: owned)
        await data.pullFromCloudKit()

        var dishes = task("Dishes")
        let oldDate = TestFixtures.date(2026, 1, 1)
        dishes.lastCompleted = oldDate
        await data.addCustomTask(dishes)
        await data.waitForCloudPushes()

        let householdID = data.activeHouseholdId
        let zone = CKRecordZone.ID(zoneName: data.activeHousehold.zoneName)
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zone)]

        // Simulate an offline completion recorded before the baseline exists.
        await data.cloudSync.updateSyncState(for: householdID) { $0.baseline = nil }
        await data.completeTask(dishes)
        let completion = try XCTUnwrap(data.completions.first { $0.taskId == dishes.id })
        owned.reset()

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        await data.waitForCloudPushes()

        let savedTask = owned.savedRecords.first { $0.recordID.recordName == dishes.id.uuidString }
        XCTAssertNotNil(savedTask, "Task timestamp must still be pushed when zone holds an older lastCompleted")
        XCTAssertEqual(
            (savedTask?["lastCompleted"] as? Date)?.timeIntervalSince1970 ?? 0,
            completion.completedAt.timeIntervalSince1970,
            accuracy: 1.0
        )
        XCTAssertTrue(owned.savedRecords.contains { $0.recordID.recordName == completion.id.uuidString })
    }

    func testRevertingFailedEditToConfirmedValueClearsUnsentChangesWarning() async {
        let profile = UserProfile()
        let dishes = task("Dishes")
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [dishes], completionIDs: [], profile: profile, supplyStock: [:]
        )

        var renamed = dishes
        renamed.name = "Wash dishes"
        database.rejectedRecordNames = [dishes.id.uuidString]
        coordinator.enqueue(snapshot(tasks: [renamed], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertEqual(results, [true])

        database.reset()
        database.rejectedRecordNames = []
        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.isEmpty)
        XCTAssertEqual(results, [true, false])
    }

    func testFailedEditOverPulledValueStillUploadsWhenRevertedToOldBaseline() async {
        let profile = UserProfile()
        let taskA = task("A", supplies: ["Soap"])
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [taskA], completionIDs: [], profile: profile,
            supplyStock: ["Soap": .inStock]
        )

        // Local edit to C / .out fails.
        let soapRecordName = SupplyStockRecord.recordID(
            for: "Soap", zoneID: CKRecordZone.ID(zoneName: household.zoneName)
        ).recordName
        var taskC = taskA
        taskC.name = "C"
        database.rejectedRecordNames = [taskA.id.uuidString, soapRecordName]
        coordinator.enqueue(snapshot(tasks: [taskC], profile: profile, supplyStock: ["Soap": .out]))
        await coordinator.waitForPushes()

        // Pull fetches housemate's B / .low while local C / .out is still unsent.
        var taskB = taskA
        taskB.name = "B"
        let unsent = await coordinator.unsentChanges(
            for: household.id, tasks: [taskC], supplyStock: ["Soap": .out]
        )
        await coordinator.recordPull(
            into: household.id, remotelyDeleted: [], tasks: [taskB], completionIDs: [],
            supplyStock: ["Soap": .low], unsent: unsent
        )

        // User reverts C -> A and .out -> .inStock: must upload against B / .low.
        database.rejectedRecordNames = []
        database.reset()
        coordinator.enqueue(snapshot(tasks: [taskA], profile: profile, supplyStock: ["Soap": .inStock]))
        await coordinator.waitForPushes()

        XCTAssertEqual(
            database.savedRecords.first { $0.recordType == RecordType.task }?["name"] as? String,
            "A"
        )
        XCTAssertEqual(
            database.savedRecords.compactMap(SupplyStockRecord.decode).first?.stock,
            .inStock
        )
    }

    func testPartialRestoreWithBaselineOnlyProtectsUnconfirmedRecords() async {
        let profile = UserProfile()
        let confirmed = task("Confirmed", supplies: ["Soap"])
        let soapRecordName = SupplyStockRecord.recordID(
            for: "Soap", zoneID: CKRecordZone.ID(zoneName: household.zoneName)
        ).recordName
        await coordinator.forgetMirror(of: household.id)

        // Task and profile succeed while supply stock fails, leaving pendingFullPush true.
        database.rejectedRecordNames = [soapRecordName]
        coordinator.enqueue(snapshot(tasks: [confirmed], profile: profile, supplyStock: ["Soap": .out]))
        await coordinator.waitForPushes()

        let state = await coordinator.syncState(for: household.id)
        XCTAssertNotNil(state.baseline)
        XCTAssertTrue(state.pendingFullPush)

        let unsent = await coordinator.unsentChanges(
            for: household.id, tasks: [confirmed], supplyStock: ["Soap": .out]
        )
        XCTAssertTrue(unsent.taskIDs.isEmpty)
        XCTAssertEqual(unsent.supplyNames, ["Soap"])
    }

    func testAnIdlePushClearsPendingFullPushAndKeepsALaterDeletion() async {
        let profile = UserProfile()
        let confirmed = task("Confirmed", supplies: ["Soap"])
        let soapRecordName = SupplyStockRecord.recordID(
            for: "Soap", zoneID: CKRecordZone.ID(zoneName: household.zoneName)
        ).recordName
        await coordinator.forgetMirror(of: household.id)

        // Partial restore failure leaves pendingFullPush true with a confirmed baseline.
        database.rejectedRecordNames = [soapRecordName]
        coordinator.enqueue(snapshot(tasks: [confirmed], profile: profile, supplyStock: ["Soap": .out]))
        await coordinator.waitForPushes()

        // Drop the failed supply: the next push has nothing to send. A deletion
        // queued before it runs waits for the save that follows.
        database.rejectedRecordNames = []
        database.reset()
        let withoutSupply = snapshot(tasks: [confirmed], profile: profile)
        let pendingDelete = UUID()
        coordinator.enqueue(withoutSupply)
        await coordinator.queueDeletion(of: [pendingDelete], in: household.id)
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.isEmpty)
        let persisted = await store.loadCloudSyncState(for: household.id)
        XCTAssertEqual(persisted.pendingDeletions, [pendingDelete])

        await coordinator.cancelDeletion(of: pendingDelete, in: household.id)
        coordinator.enqueue(withoutSupply)
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.isEmpty)
        let settled = await store.loadCloudSyncState(for: household.id)
        XCTAssertFalse(settled.pendingFullPush)
    }

    func testPullFetchingConvergedValueClearsUnconfirmedWarning() async throws {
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

        // Local edits fail to push, leaving .unsentChanges active.
        owned.rejectedRecordNames = [dishes.id.uuidString, soapRecordName]
        dishes.name = "Wash dishes"
        await data.updateTask(dishes)
        await data.setSupplyStock("Soap", stock: .out)
        await data.waitForCloudPushes()
        XCTAssertEqual(data.cloudSyncProblems[data.activeHouseholdId], .unsentChanges)

        // Meanwhile the zone already converged to the exact same values while pushes still fail.
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zone)]
        owned.stored[RecordType.supplyStock] = [
            SupplyStockRecord.record(supply: "Soap", stock: .out, zoneID: zone),
        ]

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        XCTAssertNil(data.cloudSyncProblems[data.activeHouseholdId])
    }

    /// Two shared homes on one device, the first active.
    private func makeTwoSharedHomes(owned: FakeRecordDatabase) async throws -> (DataStore, first: UUID, second: UUID) {
        _ = try await makeSharedDataStore(directory: root, owned: owned)
        let files = TaskStore(directory: root)
        let loadedIndex = await files.loadHouseholdIndex()
        var index = try XCTUnwrap(loadedIndex)
        var other = Household.newLocal(name: "Other", members: index.households[0].members)
        other.shareRecordName = "cloudkit.share"
        index.households.append(other)
        await files.saveHouseholdIndex(index)

        let data = try await makeSharedDataStore(directory: root, owned: owned)
        let first = data.activeHouseholdId
        // Give both homes a baseline.
        await data.switchHousehold(to: other.id)
        await data.switchHousehold(to: first)
        await data.waitForCloudPushes()
        return (data, first, other.id)
    }

    func testEditThatFailedToUploadIsSentAfterSwitchingHomes() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let (data, first, second) = try await makeTwoSharedHomes(owned: owned)
        let firstZone = data.activeHousehold.zoneName

        var dishes = task("Dishes", supplies: ["Soap"])
        var diary = task("Diary", supplies: ["Ink"])
        diary.isPersonal = true
        await data.addCustomTask(dishes)
        await data.addCustomTask(diary)
        await data.waitForCloudPushes()

        owned.rejectedRecordNames = [dishes.id.uuidString]
        dishes.name = "Wash dishes"
        await data.updateTask(dishes)
        diary.name = "Write diary"
        await data.updateTask(diary)
        await data.setSupplyStock("Ink", stock: .low)
        await data.waitForCloudPushes()
        await data.switchHousehold(to: second)
        await data.waitForCloudPushes()
        XCTAssertEqual(data.cloudSyncProblems[first], .unsentChanges)

        owned.rejectedRecordNames = []
        owned.reset()
        await data.resumeHouseholdSharing()
        await data.waitForCloudPushes()

        XCTAssertEqual(data.activeHouseholdId, second)
        XCTAssertNil(data.cloudSyncProblems[first])
        let sent = try XCTUnwrap(owned.savedRecords.first { $0.recordID.recordName == dishes.id.uuidString })
        XCTAssertEqual(sent.recordID.zoneID.zoneName, firstZone)
        XCTAssertEqual(sent["name"] as? String, "Wash dishes")
        let names = owned.requests.flatMap(\.saved)
        XCTAssertFalse(names.contains(diary.id.uuidString))
        XCTAssertFalse(names.contains { $0.contains("Ink") })
    }

    func testPullOfOneHomeKeepsAnotherHomesWarning() async throws {
        let owned = FakeRecordDatabase()
        owned.persistSavesToStored = true
        let (data, first, second) = try await makeTwoSharedHomes(owned: owned)

        var dishes = task("Dishes")
        await data.addCustomTask(dishes)
        await data.waitForCloudPushes()
        owned.rejectedRecordNames = [dishes.id.uuidString]
        dishes.name = "Wash dishes"
        await data.updateTask(dishes)
        await data.waitForCloudPushes()
        await data.switchHousehold(to: second)
        let pulled = await data.pullFromCloudKit()
        await data.waitForCloudPushes()

        XCTAssertTrue(pulled)
        XCTAssertNil(data.cloudSyncProblems[second])
        XCTAssertEqual(data.cloudSyncProblems[first], .unsentChanges)
    }

    func testResetAllClearsSyncStates() async {
        let profile = UserProfile()
        let dishes = task("Dishes")
        await coordinator.recordShareSnapshot(
            of: household.id, tasks: [dishes], completionIDs: [], profile: profile,
            supplyStock: ["Soap": .low]
        )
        await coordinator.queueDeletion(of: [UUID()], in: household.id)

        await store.resetAllData()
        coordinator.resetAll()

        // Cached sync state is cleared: syncState reloads empty
        // (no stale baseline or pending deletions) and enqueue sends nothing
        // until a new baseline is established.
        let reloadedState = await coordinator.syncState(for: household.id)
        XCTAssertTrue(reloadedState.pendingDeletions.isEmpty)
        XCTAssertNil(reloadedState.baseline)

        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile, supplyStock: ["Soap": .low]))
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.flatMap(\.deleted).isEmpty)
        XCTAssertTrue(database.savedRecords.isEmpty)
    }

    /// A push still in flight when its household is removed must not leave
    /// state behind for it.
    func testForgettingAHouseholdDropsItsStateEvenWithAPushInFlight() async {
        let profile = UserProfile()
        let dishes = task("Dishes")
        await seedEmptyBaseline(profile: profile)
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
        onDisk.baseline = CloudSyncBaseline()
        await store.saveCloudSyncState(onDisk, for: household.id)
        let state = await coordinator.syncState(for: household.id)
        XCTAssertEqual(state, onDisk, "Nothing was cached for the forgotten household")

        database.whileDeleting = nil
        database.reset()
        coordinator.enqueue(snapshot(tasks: [dishes], profile: profile))
        await coordinator.waitForPushes()
        XCTAssertTrue(database.requests.flatMap(\.saved).contains(dishes.id.uuidString), "The baseline was dropped")
    }
}

private actor ScriptedRecordDatabase: CloudKitRecordDatabase {
    enum Outcome { case succeed, failSaves, failDeletes }
    typealias Handler = @Sendable ([CKRecord], [CKRecord.ID]) async -> Outcome

    private var handler: Handler = { _, _ in .succeed }
    private var failedFirstB = false
    private var failedFirstDelete = false
    private(set) var savedTaskNames: [String] = []
    private(set) var succeededDeletedRecordNames: [String] = []

    func setHandler(_ handler: @escaping Handler) { self.handler = handler }
    func takeFirstB() -> Bool {
        if failedFirstB { return false }
        failedFirstB = true
        return true
    }
    func takeFirstDeleteFailure() -> Bool {
        if failedFirstDelete { return false }
        failedFirstDelete = true
        return true
    }
    func resetSaved() { savedTaskNames = [] }

    func modifyRecords(
        saving recordsToSave: [CKRecord],
        deleting recordIDsToDelete: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> (
        saveResults: [CKRecord.ID: Result<CKRecord, any Error>],
        deleteResults: [CKRecord.ID: Result<Void, any Error>]
    ) {
        let outcome = await handler(recordsToSave, recordIDsToDelete)
        var saves: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
        var deletes: [CKRecord.ID: Result<Void, any Error>] = [:]
        for record in recordsToSave {
            if outcome == .failSaves {
                saves[record.recordID] = .failure(CKError(.networkFailure))
            } else {
                saves[record.recordID] = .success(record)
                if record.recordType == RecordType.task, let name = record["name"] as? String {
                    savedTaskNames.append(name)
                }
            }
        }
        for id in recordIDsToDelete {
            if outcome == .failDeletes {
                deletes[id] = .failure(CKError(.networkFailure))
            } else {
                deletes[id] = .success(())
                succeededDeletedRecordNames.append(id.recordName)
            }
        }
        return (saves, deletes)
    }

    func zoneChanges(in zoneID: CKRecordZone.ID, since token: Data?) async throws -> CloudKitZoneChanges {
        CloudKitZoneChanges(changed: [], deleted: [], token: Data(), moreComing: false)
    }

    func record(for recordID: CKRecord.ID) async throws -> CKRecord {
        throw CKError(.unknownItem)
    }

    func allRecordZones() async throws -> [CKRecordZone] { [] }
    func deleteRecordZone(withID zoneID: CKRecordZone.ID) async throws -> CKRecordZone.ID { zoneID }
}
