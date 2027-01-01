import CloudKit
import os
import XCTest
@testable import ADultingHD

/// Records what household sync sends, standing in for a CloudKit database.
final class FakeRecordDatabase: CloudKitRecordDatabase, @unchecked Sendable {
    struct Request: Equatable {
        var saved: [String]
        var deleted: [String]
    }

    private let lock = NSLock()
    private var _requests: [Request] = []
    private var _savedRecords: [CKRecord] = []
    /// The zone's records, by record type.
    var stored: [String: [CKRecord]] = [:]
    private var _zoneError: Error?
    /// Names of the zones that exist. Deleting one drops its records.
    var zoneNames: Set<String> = []
    private(set) var deletedZoneNames: [String] = []
    /// Thrown by single-record reads and zone deletions when set.
    var recordError: Error?
    var zoneDeletionError: Error?
    /// Runs while a request that deletes records is in flight.
    var whileDeleting: (@MainActor @Sendable () async -> Void)?

    func record(for recordID: CKRecord.ID) async throws -> CKRecord {
        if let recordError { throw recordError }
        guard let record = stored.values.joined().first(where: { $0.recordID == recordID }) else {
            throw CKError(.unknownItem)
        }
        return record
    }

    func allRecordZones() async throws -> [CKRecordZone] {
        zoneNames.map { CKRecordZone(zoneName: $0) }
    }

    func deleteRecordZone(withID zoneID: CKRecordZone.ID) async throws -> CKRecordZone.ID {
        if let zoneDeletionError { throw zoneDeletionError }
        zoneNames.remove(zoneID.zoneName)
        deletedZoneNames.append(zoneID.zoneName)
        stored = stored.mapValues { $0.filter { $0.recordID.zoneID.zoneName != zoneID.zoneName } }
        return zoneID
    }

    /// Thrown by every zone-change fetch when set.
    var zoneError: Error? {
        get { lock.withLock { _zoneError } }
        set { lock.withLock { _zoneError = newValue } }
    }
    /// Record names whose save fails (the batch then fails atomically).
    var rejectedRecordNames: Set<String> = []
    /// Requests after this many throw, as when the network drops.
    var requestLimit = Int.max
    /// Makes every record deletion fail.
    var failingDeletions = false
    /// When true, successful saves update `stored` so subsequent pulls see them.
    var persistSavesToStored = false

    /// What each zone-change fetch returned, so tests can check a pull
    /// with nothing new transfers no records.
    private var _zoneFetches: [(changed: [String], deleted: [String])] = []
    /// The zone as each token handed out last saw it.
    private var snapshots: [Int: [String: CKRecord]] = [:]

    var requests: [Request] { lock.withLock { _requests } }
    var zoneFetches: [(changed: [String], deleted: [String])] { lock.withLock { _zoneFetches } }
    /// Makes every token handed out so far fail with `changeTokenExpired`.
    func expireTokens() { lock.withLock { snapshots = [:] } }
    var savedRecords: [CKRecord] { lock.withLock { _savedRecords } }
    func reset() { lock.withLock { _requests = []; _savedRecords = [] } }

    func modifyRecords(
        saving recordsToSave: [CKRecord],
        deleting recordIDsToDelete: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> (
        saveResults: [CKRecord.ID: Result<CKRecord, any Error>],
        deleteResults: [CKRecord.ID: Result<Void, any Error>]
    ) {
        if requests.count >= requestLimit { throw CKError(.networkFailure) }
        if !recordIDsToDelete.isEmpty { await whileDeleting?() }
        let deletionFails = failingDeletions && !recordIDsToDelete.isEmpty
        // Custom-zone writes are atomic, so one failure rejects the batch.
        let rejected = deletionFails || recordsToSave.contains { rejectedRecordNames.contains($0.recordID.recordName) }
        lock.withLock {
            _requests.append(Request(
                saved: recordsToSave.map(\.recordID.recordName).sorted(),
                deleted: recordIDsToDelete.map(\.recordName).sorted()
            ))
            if !rejected {
                _savedRecords += recordsToSave
                if persistSavesToStored {
                    for record in recordsToSave {
                        var list = stored[record.recordType] ?? []
                        list.removeAll { $0.recordID == record.recordID }
                        list.append(record)
                        stored[record.recordType] = list
                    }
                }
            }
            if persistSavesToStored, !deletionFails, !recordIDsToDelete.isEmpty, !(atomically && rejected) {
                let deletedIDs = Set(recordIDsToDelete)
                for key in stored.keys {
                    stored[key]?.removeAll { deletedIDs.contains($0.recordID) }
                }
            }
        }
        var saves: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
        for record in recordsToSave {
            if !rejected {
                saves[record.recordID] = .success(record)
            } else if rejectedRecordNames.contains(record.recordID.recordName) {
                saves[record.recordID] = .failure(CKError(.invalidArguments))
            } else {
                saves[record.recordID] = .failure(CKError(.batchRequestFailed))
            }
        }
        let deletion: Result<Void, any Error> = deletionFails ? .failure(CKError(.networkFailure)) : .success(())
        let deletes = Dictionary(uniqueKeysWithValues: recordIDsToDelete.map { ($0, deletion) })
        return (saves, deletes)
    }

    func zoneChanges(in zoneID: CKRecordZone.ID, since token: Data?) async throws -> CloudKitZoneChanges {
        if let zoneError { throw zoneError }
        return try lock.withLock {
            let current = Dictionary(
                stored.values.joined().map { ($0.recordID.recordName, $0) },
                uniquingKeysWith: { _, last in last }
            )
            var previous: [String: CKRecord] = [:]
            if let token {
                guard let generation = Int(String(decoding: token, as: UTF8.self)),
                      let snapshot = snapshots[generation] else { throw CKError(.changeTokenExpired) }
                previous = snapshot
            }
            let changed = current.filter { previous[$0.key] !== $0.value }
            let deleted = Set(previous.keys).subtracting(current.keys)
            let generation = (snapshots.keys.max() ?? 0) + 1
            snapshots[generation] = current
            _zoneFetches.append((changed.keys.sorted(), deleted.sorted()))
            return CloudKitZoneChanges(
                changed: Array(changed.values),
                deleted: deleted.map { CKRecord.ID(recordName: $0, zoneID: zoneID) },
                token: Data(String(generation).utf8),
                moreComing: false
            )
        }
    }
}

@MainActor
final class CloudKitPushTests: XCTestCase {
    private var owned: FakeRecordDatabase!
    private var sync: CloudKitSync!

    override func setUp() async throws {
        try await super.setUp()
        owned = FakeRecordDatabase()
        sync = CloudKitSync(owned: owned, joined: FakeRecordDatabase())
    }

    private func task(_ name: String, supplies: [String] = [], isPersonal: Bool = false) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: supplies, isActive: true
        )
        task.isPersonal = isPersonal
        return task
    }

    private func sharedHousehold() -> Household {
        var household = Household.newLocal(name: "Shared", members: [])
        household.shareRecordName = "cloudkit.share"
        return household
    }

    // MARK: - Delta pulls

    private func zoneID(_ household: Household) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: household.zoneName)
    }

    func testAPullWithNothingNewTransfersNoRecords() async throws {
        let household = sharedHousehold()
        let dishes = task("Dishes")
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zoneID(household))]

        let first = try await sync.pullAllRequired(for: household)
        let second = try await sync.pullAllRequired(for: household)

        XCTAssertEqual(owned.zoneFetches.map(\.changed), [[dishes.id.uuidString], []])
        XCTAssertEqual(first.tasks.map(\.id), [dishes.id])
        XCTAssertEqual(second.tasks.map(\.id), [dishes.id], "The cached zone still answers in full")
        XCTAssertEqual(second.recordIDs, [dishes.id])
    }

    func testARemoteDeletionLeavesTheNextPull() async throws {
        let household = sharedHousehold()
        let kept = task("Dishes")
        let deleted = task("Laundry")
        let undone = TestFixtures.completion(taskId: kept.id)
        owned.stored[RecordType.task] = [kept, deleted].map { $0.toCKRecord(zoneID: zoneID(household)) }
        owned.stored[RecordType.completion] = [undone.toCKRecord(zoneID: zoneID(household))]
        _ = try await sync.pullAllRequired(for: household)

        owned.stored[RecordType.task] = [kept.toCKRecord(zoneID: zoneID(household))]
        owned.stored[RecordType.completion] = []
        let payload = try await sync.pullAllRequired(for: household)

        XCTAssertEqual(owned.zoneFetches.last?.deleted.sorted(), [deleted.id.uuidString, undone.id.uuidString].sorted())
        XCTAssertEqual(payload.tasks.map(\.id), [kept.id])
        XCTAssertTrue(payload.completions.isEmpty)
        XCTAssertEqual(payload.recordIDs, [kept.id])
    }

    func testAnExpiredTokenFallsBackToAFullFetch() async throws {
        let household = sharedHousehold()
        let dishes = task("Dishes")
        let laundry = task("Laundry")
        owned.stored[RecordType.task] = [dishes, laundry].map { $0.toCKRecord(zoneID: zoneID(household)) }
        _ = try await sync.pullAllRequired(for: household)

        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zoneID(household))]
        owned.expireTokens()
        let payload = try await sync.pullAllRequired(for: household)

        XCTAssertEqual(payload.tasks.map(\.id), [dishes.id], "The full fetch replaces the cache, so the deleted task is gone")
        XCTAssertEqual(payload.recordIDs, [dishes.id])
    }

    func testTheZoneCachePersistsAcrossLaunches() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let household = sharedHousehold()
        let dishes = task("Dishes")
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zoneID(household))]
        _ = try await CloudKitSync(owned: owned, joined: FakeRecordDatabase(), zoneCacheDirectory: directory)
            .pullAllRequired(for: household)

        let relaunched = CloudKitSync(owned: owned, joined: FakeRecordDatabase(), zoneCacheDirectory: directory)
        let payload = try await relaunched.pullAllRequired(for: household)

        XCTAssertEqual(owned.zoneFetches.last?.changed, [], "The saved token is reused")
        XCTAssertEqual(payload.tasks.map(\.id), [dishes.id])
    }

    // MARK: - CloudKitSync

    func testPushTasksSendsSharedTasksOnly() async {
        let shared = task("Dishes")
        var personal = task("Journal")
        personal.isPersonal = true

        let landed = await sync.pushTasks([shared, personal], household: sharedHousehold())

        XCTAssertEqual(landed, [shared.id])
        XCTAssertEqual(owned.requests, [.init(saved: [shared.id.uuidString], deleted: [])],
                       "A personal task never leaves the device, and needs no marker")
    }

    func testCompletionsGoInOneRequest() async {
        let completions = (0..<3).map { _ in TestFixtures.completion() }
        let landed = await sync.pushCompletions(completions, household: sharedHousehold())
        XCTAssertEqual(landed, Set(completions.map(\.id)))
        XCTAssertEqual(owned.requests, [.init(saved: completions.map(\.id.uuidString).sorted(), deleted: [])])
    }

    func testLargePushesAreBatchedBy200() async {
        let completions = (0..<450).map { _ in TestFixtures.completion() }
        _ = await sync.pushCompletions(completions, household: sharedHousehold())
        XCTAssertEqual(owned.requests.map(\.saved.count), [200, 200, 50])
    }

    func testAtomicFailureRetriesEachRecordAndReportsTheRealOne() async {
        let good = TestFixtures.completion()
        let bad = TestFixtures.completion()
        owned.rejectedRecordNames = [bad.id.uuidString]

        let landed = await sync.pushCompletions([good, bad], household: sharedHousehold())

        XCTAssertEqual(landed, [good.id])
        XCTAssertEqual(owned.requests.count, 3, "One batch, then one retry per record")
        XCTAssertEqual(owned.savedRecords.map(\.recordID.recordName), [good.id.uuidString])
        XCTAssertTrue(sync.syncError?.contains(bad.id.uuidString) ?? false)
    }

    func testRejectedRecordsDoNotHoldBackLaterBatches() async {
        let completions = (0..<201).map { _ in TestFixtures.completion() }
        owned.rejectedRecordNames = Set(completions.prefix(200).map(\.id.uuidString))
        let landed = await sync.pushCompletions(completions, household: sharedHousehold())
        XCTAssertEqual(landed, [completions[200].id])
        XCTAssertTrue(sync.syncError?.contains(completions[0].id.uuidString) ?? false)
    }

    func testAFailedRequestKeepsWhatAlreadyLandedAndReportsEveryFailure() async {
        let completions = (0..<201).map { _ in TestFixtures.completion() }
        owned.rejectedRecordNames = [completions[0].id.uuidString]
        owned.requestLimit = 201 // the first batch, then one retry per record
        let landed = await sync.pushCompletions(completions, household: sharedHousehold())
        XCTAssertEqual(landed, Set(completions[1..<200].map(\.id)))
        XCTAssertTrue(sync.syncError?.contains(completions[0].id.uuidString) ?? false)
        XCTAssertTrue(sync.syncError?.contains(CKError(.networkFailure).localizedDescription) ?? false)
    }

    func testJoinedHouseholdsWriteToTheSharedDatabase() async {
        let joinedDB = FakeRecordDatabase()
        let sync = CloudKitSync(owned: owned, joined: joinedDB)
        let joined = Household.newJoined(name: "Theirs", members: [], zoneName: "zone", ownerUserRecordName: "_owner")

        _ = await sync.pushCompletions([TestFixtures.completion()], household: joined)

        XCTAssertTrue(owned.requests.isEmpty)
        XCTAssertEqual(joinedDB.requests.count, 1)
    }

    // MARK: - DataStore sends only what changed

    /// A loaded store whose active household is shared, with its first full
    /// upload already sent and cleared from the fake.
    private func sharedStore(ckSync: CloudKitSync? = nil) async throws -> DataStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let files = TaskStore(directory: root)
        let defaults = TestFixtures.defaults
        let sharingWasEnabled = defaults.bool(forKey: PrefKey.householdSharingEnabled)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        addTeardownBlock { defaults.set(sharingWasEnabled, forKey: PrefKey.householdSharingEnabled) }

        let setup = DataStore.isolated(store: files)
        await setup.load()
        let loaded = await files.loadHouseholdIndex()
        var index = try XCTUnwrap(loaded)
        index.households[0].shareRecordName = "cloudkit.share"
        await files.saveHouseholdIndex(index)

        let data = DataStore.isolated(store: files, ckSync: ckSync ?? sync)
        await data.load()
        await data.pullFromCloudKit()
        await data.waitForCloudPushes()
        await data.addCustomTask(task("Dishes"))
        await data.waitForCloudPushes()
        owned.reset()
        return data
    }

    func testCompletingATaskSendsThatTaskItsCompletionAndTheProfile() async throws {
        let data = try await sharedStore()
        let dishes = try XCTUnwrap(data.tasks.first)

        await data.completeTask(dishes)
        await data.waitForCloudPushes()

        let completion = try XCTUnwrap(data.completions.first)
        let saved = owned.savedRecords
        XCTAssertEqual(saved.filter { $0.recordType == RecordType.task }.map(\.recordID.recordName), [dishes.id.uuidString])
        XCTAssertEqual(saved.filter { $0.recordType == RecordType.completion }.map(\.recordID.recordName), [completion.id.uuidString])
        XCTAssertEqual(saved.filter { $0.recordType == RecordType.profile }.count, 1)
        XCTAssertTrue(owned.requests.allSatisfy { $0.deleted.isEmpty })
    }

    func testAnUnchangedSaveSendsNothing() async throws {
        let data = try await sharedStore()
        let dishes = try XCTUnwrap(data.tasks.first)

        await data.updateTask(dishes)
        await data.waitForCloudPushes()

        XCTAssertTrue(owned.requests.isEmpty)
    }

    func testDeletingATaskSendsOnlyItsDeletion() async throws {
        let data = try await sharedStore()
        let dishes = try XCTUnwrap(data.tasks.first)

        await data.deleteTask(dishes)
        await data.waitForCloudPushes()

        XCTAssertEqual(owned.requests, [.init(saved: [], deleted: [dishes.id.uuidString])])
    }

    // MARK: - Personal tasks

    func testMakingATaskPersonalDeletesItAndItsCompletionsFromTheZone() async throws {
        let data = try await sharedStore()
        await data.completeTask(try XCTUnwrap(data.tasks.first))
        await data.waitForCloudPushes()
        let completion = try XCTUnwrap(data.completions.first)
        owned.reset()

        var dishes = try XCTUnwrap(data.tasks.first)
        dishes.isPersonal = true
        await data.updateTask(dishes)
        await data.waitForCloudPushes()

        XCTAssertEqual(owned.requests, [.init(saved: [], deleted: [dishes.id.uuidString, completion.id.uuidString].sorted())])
        XCTAssertEqual(data.completions.map(\.isPersonal), [true])
        let state = await data.cloudSync.syncState(for: data.activeHouseholdId)
        XCTAssertTrue(state.pendingDeletions.isEmpty, "The deletion landed")
    }

    func testAPersonalTasksCompletionsNeverUpload() async throws {
        let data = try await sharedStore()
        var journal = task("Journal")
        journal.isPersonal = true
        await data.addCustomTask(journal)
        await data.completeTask(journal)
        await data.waitForCloudPushes()

        XCTAssertEqual(data.completions.map(\.isPersonal), [true])
        XCTAssertEqual(owned.savedRecords.map(\.recordType), [RecordType.profile], "Only the XP change goes out")
    }

    func testMakingAPersonalTaskSharedAgainSendsItInFull() async throws {
        let data = try await sharedStore()
        var dishes = try XCTUnwrap(data.tasks.first)
        dishes.isPersonal = true
        await data.updateTask(dishes)
        await data.waitForCloudPushes()
        owned.reset()

        dishes.isPersonal = false
        await data.updateTask(dishes)
        await data.waitForCloudPushes()

        XCTAssertEqual(owned.requests, [.init(saved: [dishes.id.uuidString], deleted: [])])
    }

    /// A housemate's device sees the task and its completion leave the zone
    /// and drops them like any deleted record.
    func testAHousematesDeviceDropsATaskMadePersonal() async throws {
        let housemate = try await sharedStore()
        let zone = zoneID(housemate.activeHousehold)
        let journal = task("Journal")
        let done = TestFixtures.completion(taskId: journal.id, taskName: "Journal", profileId: UUID())
        owned.stored[RecordType.task] = [journal.toCKRecord(zoneID: zone)]
        owned.stored[RecordType.completion] = [done.toCKRecord(zoneID: zone)]
        await housemate.pullFromCloudKit()
        XCTAssertTrue(housemate.tasks.contains { $0.id == journal.id })
        XCTAssertTrue(housemate.completions.contains { $0.id == done.id })

        // The owner made it personal: both records left the zone.
        owned.stored = [:]
        await housemate.pullFromCloudKit()

        XCTAssertFalse(housemate.tasks.contains { $0.id == journal.id })
        XCTAssertFalse(housemate.completions.contains { $0.id == done.id })
    }

    /// The hazard that gated #110 step 5. Devices A and B share an Apple ID.
    /// A makes a shared task personal; B's pull sees its records deleted from
    /// the zone. B takes in A's newer private iCloud files before it merges,
    /// so the task and its history stay, as personal, and B's save must not
    /// overwrite those files.
    func testTheUsersOtherDeviceGetsATaskMadePersonalBackAsPersonal() async throws {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        let defaults = TestFixtures.defaults
        let sharingWasEnabled = defaults.bool(forKey: PrefKey.householdSharingEnabled)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        addTeardownBlock { defaults.set(sharingWasEnabled, forKey: PrefKey.householdSharingEnabled) }

        let filesA = TaskStore(directory: root.appendingPathComponent("a"), cloudDirectory: cloud)
        await DataStore.isolated(store: filesA).load()
        await filesA.finishCloudReconciliationIfRemoteEmpty()
        let loadedIndex = await filesA.loadHouseholdIndex()
        var index = try XCTUnwrap(loadedIndex)
        index.households[0].shareRecordName = "cloudkit.share"
        await filesA.saveHouseholdIndex(index)
        let householdID = index.activeHouseholdId
        let zoneID = CKRecordZone.ID(zoneName: index.households[0].zoneName)

        let deviceA = DataStore.isolated(store: filesA, ckSync: sync)
        await deviceA.load()
        await deviceA.pullFromCloudKit()
        await deviceA.addCustomTask(task("Journal"))
        let journal = try XCTUnwrap(deviceA.tasks.first)
        await deviceA.completeTask(journal)
        await deviceA.waitForCloudPushes()
        let done = try XCTUnwrap(deviceA.completions.first)
        owned.stored[RecordType.task] = [journal.toCKRecord(zoneID: zoneID)]
        owned.stored[RecordType.completion] = [done.toCKRecord(zoneID: zoneID)]

        let filesB = TaskStore(directory: root.appendingPathComponent("b"), cloudDirectory: cloud)
        let deviceB = DataStore.isolated(store: filesB, ckSync: CloudKitSync(owned: owned, joined: FakeRecordDatabase()))
        await deviceB.load()
        await deviceB.pullFromCloudKit()
        XCTAssertEqual(deviceB.tasks.map(\.id), [journal.id])
        XCTAssertEqual(deviceB.completions.map(\.id), [done.id])
        // B's files are older than anything A writes from here on.
        let folderB = root.appendingPathComponent("b/households/\(householdID.uuidString)")
        for name in try FileManager.default.contentsOfDirectory(atPath: folderB.path) {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-120)],
                                                  ofItemAtPath: folderB.appendingPathComponent(name).path)
        }

        var personal = journal
        personal.isPersonal = true
        await deviceA.updateTask(personal)
        await deviceA.waitForCloudPushes()
        owned.stored = [:]

        await deviceB.pullFromCloudKit()
        XCTAssertEqual(deviceB.tasks.map(\.isPersonal), [true], "B's pull kept the task A made personal")
        XCTAssertEqual(deviceB.completions.map(\.isPersonal), [true])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let folder = cloud.appendingPathComponent("households/\(householdID.uuidString)")
        let privateTasks = try decoder.decode([HouseholdTask].self,
                                              from: Data(contentsOf: folder.appendingPathComponent("private_tasks.json")))
        let privateHistory = try decoder.decode([TaskCompletion].self,
                                                from: Data(contentsOf: folder.appendingPathComponent("private_completions.json")))
        XCTAssertEqual(privateTasks.map(\.id), [journal.id], "B's save left A's private tasks alone")
        XCTAssertEqual(privateHistory.map(\.id), [done.id], "B's save left A's private history alone")

        await deviceB.load()
        XCTAssertEqual(deviceB.tasks.map(\.id), [journal.id])
        XCTAssertEqual(deviceB.tasks.first?.isPersonal, true)
        XCTAssertEqual(deviceB.completions.map(\.isPersonal), [true])
    }

    // MARK: - Unshared zones

    /// Puts the household's zone, root and share in the fake, with nobody
    /// but the owner in the share unless `publicLink`.
    @discardableResult
    private func storeShare(of household: Household, publicLink: Bool = false) -> CKShare {
        let root = CKRecord(
            recordType: RecordType.householdRoot,
            recordID: CKRecord.ID(recordName: "household-root", zoneID: zoneID(household))
        )
        let share = CKShare(rootRecord: root)
        share.publicPermission = publicLink ? .readWrite : .none
        owned.zoneNames.insert(household.zoneName)
        owned.stored[RecordType.householdRoot] = [root]
        owned.stored[CKRecord.SystemType.share] = [share]
        return share
    }

    func testClosingAnUnsentInviteDeletesTheZoneAndKeepsLocalData() async throws {
        let data = try await sharedStore()
        await data.completeTask(try XCTUnwrap(data.tasks.first))
        await data.setSupplyStock("Dish soap", stock: .low)
        await data.waitForCloudPushes()
        let household = data.activeHousehold
        storeShare(of: household)
        // A former member's change that no pull has seen yet.
        let theirs = task("Laundry")
        owned.stored[RecordType.task] = [try XCTUnwrap(data.tasks.first), theirs]
            .map { $0.toCKRecord(zoneID: zoneID(household)) }

        await data.reconcileShareAfterInvite()

        XCTAssertEqual(owned.deletedZoneNames, [household.zoneName])
        XCTAssertNil(data.activeHousehold.shareRecordName)
        let state = await data.cloudSync.syncState(for: household.id)
        XCTAssertEqual(state, CloudSyncState())

        owned.reset()
        await data.load()
        XCTAssertEqual(Set(data.tasks.map(\.name)), ["Dishes", "Laundry"])
        XCTAssertEqual(data.completions.count, 1)
        XCTAssertEqual(data.supplyStock["Dish soap"], .low)

        // Deleted while unshared: nothing is left in CloudKit to bring it back.
        await data.deleteTask(theirs)
        await data.waitForCloudPushes()
        XCTAssertTrue(owned.requests.isEmpty)
        XCTAssertTrue(owned.stored.values.allSatisfy(\.isEmpty))
    }

    func testAShareThatMayHaveBeenSentKeepsItsZone() async throws {
        let data = try await sharedStore()
        storeShare(of: data.activeHousehold, publicLink: true)

        await data.reconcileShareAfterInvite()

        XCTAssertTrue(owned.deletedZoneNames.isEmpty)
        XCTAssertNotNil(data.activeHousehold.shareRecordName)
    }

    func testAnUnreadableShareOrFailedDeletionKeepsTheShareName() async throws {
        let data = try await sharedStore()
        storeShare(of: data.activeHousehold)

        owned.recordError = CKError(.networkFailure)
        await data.reconcileShareAfterInvite()
        XCTAssertTrue(owned.deletedZoneNames.isEmpty)
        XCTAssertNotNil(data.activeHousehold.shareRecordName)

        owned.recordError = nil
        owned.zoneDeletionError = CKError(.networkFailure)
        await data.reconcileShareAfterInvite()
        XCTAssertNotNil(data.activeHousehold.shareRecordName)

        owned.zoneDeletionError = nil
        await data.reconcileShareAfterInvite()
        XCTAssertNil(data.activeHousehold.shareRecordName)
    }

    func testSharingAgainDiscardsALeftoverZoneAndItsBookkeeping() async throws {
        let data = try await sharedStore()
        var household = data.activeHousehold
        household.shareRecordName = nil
        owned.zoneNames = [household.zoneName]
        await data.cloudSync.updateSyncState(for: household.id) { $0.seenRecordIDs = [UUID()] }

        try await data.discardUnsharedZone(of: household)

        XCTAssertEqual(owned.deletedZoneNames, [household.zoneName])
        let state = await data.cloudSync.syncState(for: household.id)
        XCTAssertEqual(state, CloudSyncState())
    }

    func testDeletingOrResettingRemovesAZoneLeftWithoutAShare() async throws {
        let data = try await sharedStore()
        var household = data.activeHousehold
        household.shareRecordName = nil
        owned.zoneNames = [household.zoneName]

        try await data.removeCloudKitDataBeforeLocalDeletion(from: [household])

        XCTAssertEqual(owned.deletedZoneNames, [household.zoneName])
    }

    // MARK: - Supply stock

    func testChangingASupplyLevelSendsOnlyThatSupply() async throws {
        let data = try await sharedStore()
        await data.addCustomTask(task("Scrub sink", supplies: ["Dish soap"]))
        await data.waitForCloudPushes()
        owned.reset()

        await data.setSupplyStock("Dish soap", stock: .low)
        await data.waitForCloudPushes()

        let saved = owned.savedRecords
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first.flatMap(SupplyStockRecord.decode)?.supply, "Dish soap")
        XCTAssertEqual(saved.first.flatMap(SupplyStockRecord.decode)?.stock, .low)

        owned.reset()
        await data.setSupplyStock("Dish soap", stock: .low)
        await data.waitForCloudPushes()
        XCTAssertTrue(owned.requests.isEmpty, "The same level again sends nothing")
    }

    func testPulledSupplyLevelsReplaceLocalOnesAndAreNotSentBack() async throws {
        let data = try await sharedStore()
        await data.addCustomTask(task("Kitchen reset", supplies: ["Sponges", "Trash bags"]))
        await data.setSupplyStock("Sponges", stock: .inStock)
        await data.waitForCloudPushes()
        let household = data.activeHousehold
        let zoneID = CKRecordZone.ID(zoneName: household.zoneName)
        owned.stored[RecordType.supplyStock] = [
            SupplyStockRecord.record(supply: "Sponges", stock: .out, zoneID: zoneID),
            SupplyStockRecord.record(supply: "Trash bags", stock: .low, zoneID: zoneID),
        ]
        owned.reset()

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        await data.waitForCloudPushes()

        XCTAssertEqual(data.supplyStock["Sponges"], .out)
        XCTAssertEqual(data.supplyStock["Trash bags"], .low)
        XCTAssertFalse(owned.savedRecords.contains { $0.recordType == RecordType.supplyStock })
    }

    // MARK: - Silent pushes

    func testAPushReportsNewDataOnlyAfterItsPull() async throws {
        let data = try await sharedStore()
        let journal = task("Journal")
        owned.stored[RecordType.task] = [journal.toCKRecord(zoneID: zoneID(data.activeHousehold))]

        let result = await data.handleRemoteCloudKitChange()

        XCTAssertEqual(result, .newData)
        XCTAssertTrue(data.tasks.contains { $0.id == journal.id })
    }

    func testPushesArrivingDuringAReloadShareOnePullAndWaitForIt() async throws {
        let data = try await sharedStore()
        let fetches = owned.zoneFetches.count
        // Stands in for a reload that is still running when the pushes land.
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        let reload = Task { await data.reloads.run(.local) { for await _ in gate {} } }
        while !data.reloads.isRunning { await Task.yield() }

        let first = Task { await data.handleRemoteCloudKitChange() }
        let second = Task { await data.handleRemoteCloudKitChange() }
        // The main actor runs tasks in order, so both pushes are waiting now.
        await Task {}.value
        XCTAssertEqual(owned.zoneFetches.count, fetches)
        release.finish()
        await reload.value

        let results = await [first.value, second.value]
        XCTAssertEqual(results, [.newData, .newData])
        XCTAssertEqual(owned.zoneFetches.count, fetches + 1)
    }

    func testAPushWhosePullFailsReportsFailure() async throws {
        let data = try await sharedStore()
        owned.zoneError = CKError(.networkFailure)

        let result = await data.handleRemoteCloudKitChange()

        XCTAssertEqual(result, .failed)
    }

    func testAPushWithSharingOffHasNoData() async throws {
        let data = try await sharedStore()
        data.defaults.set(false, forKey: PrefKey.householdSharingEnabled)
        let fetches = owned.zoneFetches.count

        let result = await data.handleRemoteCloudKitChange()

        XCTAssertEqual(result, .noData)
        XCTAssertEqual(owned.zoneFetches.count, fetches)
    }

    // MARK: - Personal supply stock filtering

    func testPersonalOnlySupplyStockNeverUploadsToCloudKit() async throws {
        let data = try await sharedStore()
        await data.addCustomTask(task("Skincare", supplies: ["Private serum"], isPersonal: true))
        await data.waitForCloudPushes()
        owned.reset()

        await data.setSupplyStock("Private serum", stock: .low)
        await data.setSupplyStock("Unreferenced item", stock: .out)
        await data.waitForCloudPushes()

        XCTAssertEqual(data.supplyStock["Private serum"], .low)
        XCTAssertEqual(data.supplyStock["Unreferenced item"], .out)
        XCTAssertTrue(
            owned.savedRecords.filter { $0.recordType == RecordType.supplyStock }.isEmpty,
            "Supplies used only by personal tasks or unreferenced by shared tasks must stay local"
        )
        XCTAssertTrue(owned.requests.isEmpty)
    }

    func testSupplyUsedByBothSharedAndPersonalTaskStillSyncsToCloudKit() async throws {
        let data = try await sharedStore()
        await data.addCustomTask(task("Wipe counters", supplies: ["Paper towels"]))
        await data.addCustomTask(task("Desk tidy", supplies: ["Paper towels", "Monitor wipes"], isPersonal: true))
        await data.waitForCloudPushes()
        owned.reset()

        await data.setSupplyStock("Paper towels", stock: .low)
        await data.setSupplyStock("Monitor wipes", stock: .out)
        await data.waitForCloudPushes()

        let savedSupplies = owned.savedRecords.compactMap(SupplyStockRecord.decode)
        XCTAssertEqual(savedSupplies.map(\.supply), ["Paper towels"])
        XCTAssertEqual(savedSupplies.map(\.stock), [.low])
    }

    func testInvitingAgainKeepsAHousematesUnpulledChanges() async throws {
        owned.persistSavesToStored = true
        let data = try await sharedStore()
        await data.addCustomTask(task("Laundry"))
        await data.completeTask(try XCTUnwrap(data.tasks.first { $0.name == "Dishes" }))
        await data.pullFromCloudKit()
        XCTAssertEqual(owned.stored[RecordType.completion]?.count, 1)
        let household = data.activeHousehold
        var dishes = try XCTUnwrap(data.tasks.first { $0.name == "Dishes" })
        // A housemate renames one chore and deletes the other.
        dishes.name = "Wash dishes"
        owned.zoneNames = [household.zoneName]
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zoneID(household))]

        // A chore added here hasn't reached the zone.
        let vacuum = task("Vacuum")
        owned.rejectedRecordNames = [vacuum.id.uuidString]
        await data.addCustomTask(vacuum)

        try await data.reconcileZoneBeforeSharing(household)
        XCTAssertEqual(Set(data.tasks.map(\.name)), ["Wash dishes", "Vacuum"])
        owned.rejectedRecordNames = []
        // Before the snapshot goes up, the housemate renames it again and this
        // user undoes the completion on another device.
        dishes.name = "Wash and dry dishes"
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zoneID(household))]
        owned.stored[RecordType.completion] = []
        try await data.uploadInitialShareSnapshotWhileSerialized(for: household)

        let zoneTasks = owned.stored[RecordType.task]?.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(zoneTasks ?? []), ["Wash and dry dishes", "Vacuum"])
        XCTAssertEqual(owned.stored[RecordType.completion], [])
        XCTAssertTrue(owned.deletedZoneNames.isEmpty)
    }

    func testInvitingAgainStopsWhenHousematesChangesCannotBeRead() async throws {
        let data = try await sharedStore()
        await data.completeTask(try XCTUnwrap(data.tasks.first))
        let household = data.activeHousehold
        owned.zoneNames = [household.zoneName]
        owned.zoneError = CKError(.networkFailure)
        do {
            try await data.reconcileZoneBeforeSharing(household)
            XCTFail("The snapshot must not replace records this device could not read")
        } catch CloudKitSyncError.shareCreationFailed { }

        // Another device removed the zone: the new one gets everything again.
        owned.zoneNames = []
        owned.zoneError = nil
        try await data.reconcileZoneBeforeSharing(household)
        owned.reset()
        try await data.uploadInitialShareSnapshotWhileSerialized(for: household)
        XCTAssertEqual(owned.savedRecords.filter { $0.recordType == RecordType.task }.map { $0["name"] as? String }, ["Dishes"])
        XCTAssertEqual(owned.savedRecords.filter { $0.recordType == RecordType.completion }.count, 1)
        XCTAssertEqual(data.tasks.map(\.name), ["Dishes"])
    }

    func testInvitingFromADeviceThatDoesNotKnowTheHomeIsSharedPullsFirst() async throws {
        owned.persistSavesToStored = true
        let data = await unsharedStore()
        await data.addCustomTask(task("Dishes"))
        let household = data.activeHousehold
        XCTAssertNil(household.shareRecordName)
        // Another of the owner's devices shared the home, and a housemate
        // renamed the chore; neither has reached this device's index.
        let share = storeShare(of: household, publicLink: true)
        var dishes = try XCTUnwrap(data.tasks.first { $0.name == "Dishes" })
        dishes.name = "Wash dishes"
        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zoneID(household))]

        try await data.reconcileZoneBeforeSharing(household)
        try await data.uploadInitialShareSnapshotWhileSerialized(for: data.activeHousehold)

        XCTAssertEqual(data.activeHousehold.shareRecordName, share.recordID.recordName)
        XCTAssertEqual(data.tasks.filter { $0.id == dishes.id }.map(\.name), ["Wash dishes"])
        let zoneDishes = owned.stored[RecordType.task]?.filter { $0.recordID.recordName == dishes.id.uuidString }
        XCTAssertEqual(zoneDishes?.compactMap { $0["name"] as? String }, ["Wash dishes"])
        XCTAssertTrue(owned.deletedZoneNames.isEmpty)
    }

    func testInitialShareSnapshotExcludesPersonalOnlySuppliesAndDeletesStaleOnes() async throws {
        let data = try await sharedStore()
        let sharedTask = task("Wipe counters", supplies: ["Paper towels", "All-purpose spray"])
        let personalTask = task("Skincare", supplies: ["Paper towels", "Private serum"], isPersonal: true)
        await data.addCustomTask(sharedTask)
        await data.addCustomTask(personalTask)
        await data.setSupplyStock("Paper towels", stock: .inStock)
        await data.setSupplyStock("Private serum", stock: .low)
        await data.setSupplyStock("Orphaned supply", stock: .out)
        await data.waitForCloudPushes()
        owned.reset()

        let household = data.activeHousehold
        // Sharing a home for the first time, or again, starts with no baseline.
        await data.cloudSync.updateSyncState(for: household.id) { $0 = CloudSyncState() }
        let zone = zoneID(household)
        // Simulate a stale cloud-only supply record uploaded by an older client
        // that is absent from both local tasks and local supplyStock.
        owned.stored[RecordType.supplyStock] = [
            SupplyStockRecord.record(supply: "Cloud-only stale supply", stock: .low, zoneID: zone),
            SupplyStockRecord.record(supply: "Paper towels", stock: .inStock, zoneID: zone),
        ]
        try await data.uploadInitialShareSnapshotWhileSerialized(for: household)

        let savedSupplies = owned.savedRecords.compactMap(SupplyStockRecord.decode)
        XCTAssertEqual(savedSupplies.map(\.supply), ["Paper towels"])
        XCTAssertEqual(savedSupplies.map(\.stock), [.inStock])

        let deletedNames = Set(owned.requests.flatMap(\.deleted))
        XCTAssertTrue(deletedNames.contains(personalTask.id.uuidString))
        XCTAssertTrue(deletedNames.contains(SupplyStockRecord.recordID(for: "Private serum", zoneID: zone).recordName))
        XCTAssertTrue(deletedNames.contains(SupplyStockRecord.recordID(for: "Orphaned supply", zoneID: zone).recordName))
        XCTAssertTrue(deletedNames.contains(SupplyStockRecord.recordID(for: "Cloud-only stale supply", zoneID: zone).recordName))
        XCTAssertFalse(deletedNames.contains(SupplyStockRecord.recordID(for: "Paper towels", zoneID: zone).recordName))
        XCTAssertFalse(deletedNames.contains(SupplyStockRecord.recordID(for: "All-purpose spray", zoneID: zone).recordName))
    }

    func testMakingSharedTaskPersonalDeletesOrphanedSupplyRecordsWhileKeepingLocalStock() async throws {
        let data = try await sharedStore()
        var bathTask = task("Clean tub", supplies: ["Tub scrub", "Sponges"])
        let sinkTask = task("Clean sink", supplies: ["Sponges"])
        await data.addCustomTask(bathTask)
        await data.addCustomTask(sinkTask)
        await data.setSupplyStock("Tub scrub", stock: .low)
        await data.setSupplyStock("Sponges", stock: .inStock)
        await data.waitForCloudPushes()
        owned.reset()

        bathTask.isPersonal = true
        await data.updateTask(bathTask)
        await data.waitForCloudPushes()

        let zone = zoneID(data.activeHousehold)
        let tubScrubRecordName = SupplyStockRecord.recordID(for: "Tub scrub", zoneID: zone).recordName
        let spongesRecordName = SupplyStockRecord.recordID(for: "Sponges", zoneID: zone).recordName
        XCTAssertEqual(
            owned.requests,
            [.init(saved: [], deleted: [bathTask.id.uuidString, tubScrubRecordName].sorted())]
        )
        XCTAssertFalse(owned.requests.flatMap(\.deleted).contains(spongesRecordName),
                       "Sponges is still referenced by a remaining shared task")
        XCTAssertEqual(data.supplyStock["Tub scrub"], .low, "Local supply stock stays intact")
        XCTAssertEqual(data.supplyStock["Sponges"], .inStock)
        let state = await data.cloudSync.syncState(for: data.activeHouseholdId)
        XCTAssertTrue(state.pendingSupplyDeletions.isEmpty, "The supply deletion landed")

        // Making the task shared again re-uploads its supply stock.
        owned.reset()
        bathTask.isPersonal = false
        await data.updateTask(bathTask)
        await data.waitForCloudPushes()
        XCTAssertEqual(owned.savedRecords.compactMap(SupplyStockRecord.decode).map(\.supply), ["Tub scrub"])
    }

    func testRemovingSupplyFromLastSharedTaskDeletesItsCloudRecord() async throws {
        let data = try await sharedStore()
        var wipeTask = task("Wipe counters", supplies: ["Counter spray", "Paper towels"])
        let personalTask = task("Skincare", supplies: ["Counter spray"], isPersonal: true)
        await data.addCustomTask(wipeTask)
        await data.addCustomTask(personalTask)
        await data.setSupplyStock("Counter spray", stock: .low)
        await data.setSupplyStock("Paper towels", stock: .inStock)
        await data.waitForCloudPushes()
        owned.reset()

        wipeTask.supplies = ["Paper towels"]
        await data.updateTask(wipeTask)
        await data.waitForCloudPushes()

        let zone = zoneID(data.activeHousehold)
        let counterSprayRecordName = SupplyStockRecord.recordID(for: "Counter spray", zoneID: zone).recordName
        XCTAssertTrue(owned.requests.flatMap(\.deleted).contains(counterSprayRecordName))
        XCTAssertEqual(data.supplyStock["Counter spray"], .low, "Local stock stays intact")
    }

    func testPullReconcilesAndDeletesStalePersonalOnlySupplyRecordsFromZone() async throws {
        let data = try await sharedStore()
        await data.addCustomTask(task("Wipe counters", supplies: ["Sponges"]))
        await data.addCustomTask(task("Skincare", supplies: ["Private serum"], isPersonal: true))
        await data.waitForCloudPushes()
        let zone = zoneID(data.activeHousehold)
        owned.stored[RecordType.supplyStock] = [
            SupplyStockRecord.record(supply: "Sponges", stock: .inStock, zoneID: zone),
            SupplyStockRecord.record(supply: "Private serum", stock: .low, zoneID: zone),
        ]
        owned.reset()

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        await data.waitForCloudPushes()

        let deletedNames = Set(owned.requests.flatMap(\.deleted))
        XCTAssertTrue(deletedNames.contains(SupplyStockRecord.recordID(for: "Private serum", zoneID: zone).recordName))
        XCTAssertFalse(deletedNames.contains(SupplyStockRecord.recordID(for: "Sponges", zoneID: zone).recordName))
    }

    // MARK: - Completion authorship verification

    func testOtherCloudKitUserPredicate() {
        XCTAssertFalse(CloudKitSync.isOtherCloudKitUser(nil))
        XCTAssertFalse(CloudKitSync.isOtherCloudKitUser(CKCurrentUserDefaultName))
        XCTAssertTrue(CloudKitSync.isOtherCloudKitUser("_housemate"))
        XCTAssertTrue(CloudKitSync.isOtherCloudKitUser("_attacker"))
    }

    func testPullFlagsCompletionsAuthoredOrModifiedByAnotherCloudKitUser() async throws {
        let household = sharedHousehold()
        let zone = zoneID(household)
        let dishes = task("Dishes")
        let byOther = TestFixtures.completion(taskId: dishes.id, profileId: UUID())
        let tampered = TestFixtures.completion(taskId: dishes.id, profileId: UUID())
        let sameAppleID = TestFixtures.completion(taskId: dishes.id, profileId: UUID())
        let inMemory = TestFixtures.completion(taskId: dishes.id, profileId: UUID())
        let undecodableID = UUID()
        let undecodableRecord = CKRecord(
            recordType: RecordType.completion,
            recordID: CKRecord.ID(recordName: undecodableID.uuidString, zoneID: zone)
        )

        let authorshipByRecordName: [String: (creator: String?, lastModifier: String?)] = [
            byOther.id.uuidString: ("_housemate", "_housemate"),
            tampered.id.uuidString: (CKCurrentUserDefaultName, "_attacker"),
            sameAppleID.id.uuidString: (CKCurrentUserDefaultName, CKCurrentUserDefaultName),
            undecodableID.uuidString: ("_attacker", "_attacker"),
        ]
        let authoredSync = CloudKitSync(owned: owned, joined: FakeRecordDatabase()) { record in
            authorshipByRecordName[record.recordID.recordName] ?? (nil, nil)
        }

        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zone)]
        owned.stored[RecordType.completion] = [byOther, tampered, sameAppleID, inMemory]
            .map { $0.toCKRecord(zoneID: zone) } + [undecodableRecord]

        let payload = try await authoredSync.pullAllRequired(for: household)

        XCTAssertEqual(payload.otherUserCreatedCompletionIDs, [byOther.id, undecodableID])
        XCTAssertEqual(payload.otherUserModifiedCompletionIDs, [byOther.id, tampered.id, undecodableID])
        XCTAssertTrue(payload.isOtherUserCompletion(byOther.id))
        XCTAssertTrue(payload.isOtherUserCompletion(tampered.id))
        XCTAssertTrue(payload.isOtherUserCompletion(undecodableID))
        XCTAssertFalse(payload.isOtherUserCompletion(sameAppleID.id))
        XCTAssertFalse(payload.isOtherUserCompletion(inMemory.id))
    }

    func testPullDropsSpoofedAndUnattributedOtherUserCompletionsWhileKeepingValidOnes() async throws {
        let authorshipByRecordName = OSAllocatedUnfairLock(initialState: [String: (creator: String?, lastModifier: String?)]())
        let authoredSync = CloudKitSync(owned: owned, joined: FakeRecordDatabase()) { record in
            authorshipByRecordName.withLock { $0[record.recordID.recordName] } ?? (nil, nil)
        }
        let data = try await sharedStore(ckSync: authoredSync)
        let dishes = try XCTUnwrap(data.tasks.first)
        let zone = zoneID(data.activeHousehold)
        let housemateID = UUID()
        let now = Date()

        let spoofedProfile = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: now, xp: 999, profileId: data.profile.id
        )
        let tamperedOwn = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: now.addingTimeInterval(-10), xp: 999, profileId: data.profile.id
        )
        let unattributedOther = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: now.addingTimeInterval(-20), xp: 999, profileId: nil
        )
        let validHousemate = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: now.addingTimeInterval(-30), profileId: housemateID
        )
        let validSameAppleID = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: now.addingTimeInterval(-40), profileId: data.profile.id
        )
        let validLegacySameAppleID = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: now.addingTimeInterval(-50), profileId: nil
        )
        let validInMemory = TestFixtures.completion(
            taskId: dishes.id, taskName: dishes.name, at: now.addingTimeInterval(-60), profileId: data.profile.id
        )

        let written: [String: (creator: String?, lastModifier: String?)] = [
            spoofedProfile.id.uuidString: ("_attacker", "_attacker"),
            tamperedOwn.id.uuidString: (CKCurrentUserDefaultName, "_attacker"),
            unattributedOther.id.uuidString: ("_attacker", "_attacker"),
            validHousemate.id.uuidString: ("_housemate", "_housemate"),
            validSameAppleID.id.uuidString: (CKCurrentUserDefaultName, CKCurrentUserDefaultName),
            validLegacySameAppleID.id.uuidString: (CKCurrentUserDefaultName, CKCurrentUserDefaultName),
        ]
        authorshipByRecordName.withLock { $0 = written }

        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zone)]
        owned.stored[RecordType.completion] = [
            spoofedProfile, tamperedOwn, unattributedOther,
            validHousemate, validSameAppleID, validLegacySameAppleID, validInMemory,
        ].map { $0.toCKRecord(zoneID: zone) }

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)

        XCTAssertEqual(
            Set(data.completions.map(\.id)),
            [validHousemate.id, validSameAppleID.id, validLegacySameAppleID.id, validInMemory.id]
        )
        XCTAssertEqual(
            Set(data.personalCompletions.map(\.id)),
            [validSameAppleID.id, validLegacySameAppleID.id, validInMemory.id]
        )
        let syncedSameAppleID = try XCTUnwrap(data.completions.first { $0.id == validSameAppleID.id })
        let syncedHousemate = try XCTUnwrap(data.completions.first { $0.id == validHousemate.id })
        XCTAssertTrue(data.canUndoCompletion(syncedSameAppleID))
        XCTAssertFalse(data.canUndoCompletion(syncedHousemate))
    }

    func testPullAcceptsCurrentUsersOwnCompletionsWithConcreteUserRecordName() async throws {
        let concreteUser = "_currentAccountRecordID"
        let authorshipByRecordName = OSAllocatedUnfairLock(initialState: [String: (creator: String?, lastModifier: String?)]())
        let sync = CloudKitSync(
            owned: owned,
            joined: FakeRecordDatabase(),
            recordAuthorship: { record in
                authorshipByRecordName.withLock { $0[record.recordID.recordName] } ?? (nil, nil)
            },
            currentUserRecordName: concreteUser
        )
        let data = try await sharedStore(ckSync: sync)
        let dishes = task("Dishes")
        await data.addCustomTask(dishes)
        await data.waitForCloudPushes()
        let zone = zoneID(data.activeHousehold)

        let ownFromOtherDevice = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 2, 1),
            profileId: data.profile.id, householdId: data.activeHouseholdId
        )
        let spoofedFromOtherUser = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 2, 2),
            profileId: data.profile.id, householdId: data.activeHouseholdId
        )
        let ownID = ownFromOtherDevice.id.uuidString
        authorshipByRecordName.withLock { $0[ownID] = (concreteUser, concreteUser) }
        let spoofedID = spoofedFromOtherUser.id.uuidString
        authorshipByRecordName.withLock { $0[spoofedID] = ("_otherUser", "_otherUser") }

        owned.stored[RecordType.task] = [dishes.toCKRecord(zoneID: zone)]
        owned.stored[RecordType.completion] = [
            ownFromOtherDevice.toCKRecord(zoneID: zone),
            spoofedFromOtherUser.toCKRecord(zoneID: zone),
        ]

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        XCTAssertEqual(data.completions.map(\.id), [ownFromOtherDevice.id])
    }

    // MARK: - Avatar sync

    private func unsharedStore() async -> DataStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let data = DataStore.isolated(store: TaskStore(directory: root), ckSync: sync)
        await data.load()
        return data
    }

    private func assertSyncedAvatar(
        _ item: AvatarItem,
        in data: DataStore,
        expectCloudPush: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            data.householdProfiles.first?.avatarState.equipped(slot: .character),
            item.id,
            file: file,
            line: line
        )
        XCTAssertEqual(
            WeeklyLeaderboard.entries(members: data.householdProfiles, completions: data.householdContributions)
                .first?.profile.avatarState.equipped(slot: .character),
            item.id,
            file: file,
            line: line
        )
        if expectCloudPush {
            XCTAssertEqual(owned.savedRecords.map(\.recordType), [RecordType.profile], file: file, line: line)
            XCTAssertEqual(owned.requests.count, 1, file: file, line: line)
            let decoded = owned.savedRecords.first.flatMap(UserProfile.init(from:))
            XCTAssertEqual(decoded?.avatarState.equipped(slot: .character), item.id, file: file, line: line)
        } else {
            XCTAssertTrue(owned.requests.isEmpty, file: file, line: line)
        }
    }

    func testPurchaseAvatarItemUpdatesHouseholdAndPushesOnlyProfileWhenShared() async throws {
        let data = try await sharedStore()
        let cat = try XCTUnwrap(avatarShopItems.first { $0.id == "cat" })
        data.profile.coins = cat.cost

        await data.purchaseAvatarItem(cat)
        await data.waitForCloudPushes()

        assertSyncedAvatar(cat, in: data, expectCloudPush: true)
    }

    func testEquipAvatarItemUpdatesHouseholdAndPushesOnlyProfileWhenShared() async throws {
        let data = try await sharedStore()
        let cat = try XCTUnwrap(avatarShopItems.first { $0.id == "cat" })
        let person = try XCTUnwrap(avatarShopItems.first { $0.id == "person" })
        data.profile.coins = cat.cost
        await data.purchaseAvatarItem(cat)
        await data.waitForCloudPushes()
        owned.reset()

        await data.equipAvatarItem(person)
        await data.waitForCloudPushes()

        assertSyncedAvatar(person, in: data, expectCloudPush: true)
    }

    func testPurchaseAvatarItemUpdatesHouseholdWithoutCloudPushWhenUnshared() async throws {
        let data = await unsharedStore()
        let cat = try XCTUnwrap(avatarShopItems.first { $0.id == "cat" })
        data.profile.coins = cat.cost

        await data.purchaseAvatarItem(cat)
        await data.waitForCloudPushes()

        assertSyncedAvatar(cat, in: data, expectCloudPush: false)
    }

    func testEquipAvatarItemUpdatesHouseholdWithoutCloudPushWhenUnshared() async throws {
        let data = await unsharedStore()
        let cat = try XCTUnwrap(avatarShopItems.first { $0.id == "cat" })
        let person = try XCTUnwrap(avatarShopItems.first { $0.id == "person" })
        data.profile.coins = cat.cost
        await data.purchaseAvatarItem(cat)
        await data.waitForCloudPushes()
        owned.reset()

        await data.equipAvatarItem(person)
        await data.waitForCloudPushes()

        assertSyncedAvatar(person, in: data, expectCloudPush: false)
    }
}
