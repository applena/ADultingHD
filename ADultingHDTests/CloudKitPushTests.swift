import CloudKit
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
    /// Records each query returns, by record type.
    var stored: [String: [CKRecord]] = [:]
    /// Record names whose save fails (the batch then fails atomically).
    var rejectedRecordNames: Set<String> = []

    var requests: [Request] { lock.withLock { _requests } }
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
        let rejected = recordsToSave.contains { rejectedRecordNames.contains($0.recordID.recordName) }
        lock.withLock {
            _requests.append(Request(
                saved: recordsToSave.map(\.recordID.recordName).sorted(),
                deleted: recordIDsToDelete.map(\.recordName).sorted()
            ))
            if !rejected { _savedRecords += recordsToSave }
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
        let deletes = Dictionary(uniqueKeysWithValues: recordIDsToDelete.map { ($0, Result<Void, any Error>.success(())) })
        return (saves, deletes)
    }

    func recordsPage(
        matching query: CKQuery, in zoneID: CKRecordZone.ID, continuingFrom cursor: CKQueryOperation.Cursor?
    ) async throws -> (records: [CKRecord], cursor: CKQueryOperation.Cursor?) {
        (stored[query.recordType] ?? [], nil)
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

    private func task(_ name: String) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
    }

    private func sharedHousehold() -> Household {
        var household = Household.newLocal(name: "Shared", members: [])
        household.shareRecordName = "cloudkit.share"
        return household
    }

    // MARK: - CloudKitSync

    func testPushTasksSendsSharedTasksAndPersonalMarkersOnly() async {
        let shared = task("Dishes")
        var personal = task("Journal")
        personal.isPersonal = true

        let ok = await sync.pushTasks([shared, personal], household: sharedHousehold())

        XCTAssertTrue(ok)
        let saved = owned.requests.flatMap(\.saved)
        XCTAssertTrue(saved.contains(shared.id.uuidString))
        XCTAssertFalse(saved.contains(personal.id.uuidString), "A personal task never leaves the device")
        XCTAssertEqual(owned.savedRecords.filter { $0.recordType == RecordType.personalTaskTombstone }.count, 1)
    }

    func testCompletionsGoInOneRequest() async {
        let completions = (0..<3).map { _ in TestFixtures.completion() }
        let ok = await sync.pushCompletions(completions, household: sharedHousehold())
        XCTAssertTrue(ok)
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

        let ok = await sync.pushCompletions([good, bad], household: sharedHousehold())

        XCTAssertFalse(ok)
        XCTAssertEqual(owned.requests.count, 3, "One batch, then one retry per record")
        XCTAssertEqual(owned.savedRecords.map(\.recordID.recordName), [good.id.uuidString])
        XCTAssertTrue(sync.syncError?.contains(bad.id.uuidString) ?? false)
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
    private func sharedStore() async throws -> DataStore {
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

        let data = DataStore.isolated(store: files, ckSync: sync)
        await data.load()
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

    // MARK: - Supply stock

    func testChangingASupplyLevelSendsOnlyThatSupply() async throws {
        let data = try await sharedStore()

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
}
