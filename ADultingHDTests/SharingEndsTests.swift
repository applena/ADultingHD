import CloudKit
import XCTest
@testable import ADultingHD

/// #276: while a home is shared, iCloud holds only its personal records. Once
/// sharing ends nothing else carries the rest, so iCloud must get them all.
@MainActor
final class SharingEndsTests: XCTestCase {
    private let owned = FakeRecordDatabase()
    private let joined = FakeRecordDatabase()

    private func chore(_ name: String, personal: Bool = false, supplies: [String] = []) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: nil, frequency: .daily,
            estimatedMinutes: 10, difficulty: .easy, supplies: supplies, isActive: true
        )
        task.isPersonal = personal
        return task
    }

    /// A phone with a shared home open, holding a shared and a personal
    /// chore, each completed once, and their supply levels.
    private struct Fixture {
        let root: URL
        let home: Household
        let phone: DataStore
        var cloud: URL { root.appendingPathComponent("cloud") }

        func file(_ name: String) -> URL { cloud.appendingPathComponent("households/\(home.id.uuidString)/\(name)") }
        var fullFiles: [String] {
            ["tasks.json", "task_planning.json", "completions.json", "supply_stock.json"]
                .filter { FileManager.default.fileExists(atPath: file($0).path) }
        }
    }

    private func device(_ folder: URL, cloud: URL, sync: CloudKitSync = .makeOfflineFixture()) async throws -> DataStore {
        let defaults = try freshPreferences()
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        let app = DataStore(
            store: TaskStore(directory: folder, cloudDirectory: cloud),
            defaults: defaults, widgetDefaults: nil, ckSync: sync
        )
        await app.load()
        return app
    }

    private func fixture(joinedHome: Bool = false) async throws -> Fixture {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        let player = UserProfile(name: "Alex")
        var home = Household.newLocal(name: "Home", members: [player])
        home.shareRecordName = "share"
        if joinedHome {
            home = Household.newJoined(name: "Home", members: [player], zoneName: "zone", ownerUserRecordName: "_owner")
        }
        let cabin = Household.newLocal(name: "Cabin", members: [player])
        let seed = TaskStore(directory: root.appendingPathComponent("seed"), cloudDirectory: cloud)
        await seed.saveHouseholdIndex(HouseholdIndex(
            households: [home, cabin], activeHouseholdId: home.id, schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        await seed.saveProfile(player)
        await seed.saveTasks([chore("Chop wood")], for: cabin.id, mirror: .all)

        let phone = try await device(
            root.appendingPathComponent("phone"), cloud: cloud, sync: CloudKitSync(owned: owned, joined: joined)
        )
        await phone.addCustomTask(chore("Dishes", supplies: ["Soap"]))
        await phone.addCustomTask(chore("Journal", personal: true, supplies: ["Pen"]))
        for task in phone.tasks { await phone.completeTask(task) }
        await phone.setSupplyStock("Soap", stock: .low)
        await phone.setSupplyStock("Pen", stock: .out)
        await phone.waitForCloudPushes()
        let fixture = Fixture(root: root, home: home, phone: phone)
        XCTAssertEqual(fixture.fullFiles, [], "iCloud holds only personal records while the home is shared")
        return fixture
    }

    /// Full files from before the home was shared. Dated later than the
    /// phone's, as when another device's clock is ahead.
    private func leaveOldFullFiles(_ fixture: Fixture) async throws {
        let id = fixture.home.id
        let old = chore("Before sharing", supplies: ["Bleach"])
        let store = TaskStore(directory: fixture.root.appendingPathComponent("old"), cloudDirectory: fixture.cloud)
        await store.saveTasks([old], for: id, mirror: .all)
        await store.saveSupplyStock(["Bleach": .out], for: id, mirror: .all)
        let done = TaskCompletion(taskId: old.id, taskName: old.name, xpEarned: 10, householdId: id)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([done]).write(to: fixture.file("completions.json"))
        XCTAssertEqual(fixture.fullFiles.count, 4)
        for name in fixture.fullFiles {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                                                  ofItemAtPath: fixture.file(name).path)
        }
    }

    /// What a new device with the same iCloud account shows for the home.
    private func assertANewDeviceHasEverything(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) async throws {
        let mac = try await device(fixture.root.appendingPathComponent(UUID().uuidString), cloud: fixture.cloud)
        if mac.activeHouseholdId != fixture.home.id { await mac.switchHousehold(to: fixture.home.id) }
        XCTAssertFalse(mac.activeHousehold.isCloudBacked, file: file, line: line)
        XCTAssertEqual(mac.tasks.map(\.name).sorted(), ["Dishes", "Journal"], file: file, line: line)
        XCTAssertEqual(mac.tasks.filter(\.isPersonal).map(\.name), ["Journal"], file: file, line: line)
        let history = mac.completions.filter { $0.householdId == fixture.home.id }
        XCTAssertEqual(history.map(\.taskName).sorted(), ["Dishes", "Journal"], file: file, line: line)
        XCTAssertEqual(mac.supplyStock, ["Soap": .low, "Pen": .out], file: file, line: line)
    }

    func testStopSharingPutsTheWholeHomeInICloud() async throws {
        for hasOldFiles in [false, true] {
            let fixture = try await fixture()
            if hasOldFiles { try await leaveOldFullFiles(fixture) }

            await fixture.phone.reconcileShareAfterInvite()

            XCTAssertNil(fixture.phone.activeHousehold.shareRecordName)
            try await assertANewDeviceHasEverything(fixture)
        }
    }

    func testAFailedZoneDeletionWritesNoFullFiles() async throws {
        let fixture = try await fixture()
        owned.zoneDeletionError = CKError(.networkFailure)

        await fixture.phone.reconcileShareAfterInvite()

        XCTAssertNotNil(fixture.phone.activeHousehold.shareRecordName)
        XCTAssertEqual(fixture.fullFiles, [])
    }

    func testAPrivateCopyPutsTheWholeHomeInICloud() async throws {
        for (isOpen, hasOldFiles) in [(true, false), (true, true), (false, false), (false, true)] {
            let fixture = try await fixture(joinedHome: true)
            if !isOpen {
                let cabin = try XCTUnwrap(fixture.phone.listHouseholds().last)
                await fixture.phone.switchHousehold(to: cabin.id)
            }
            if hasOldFiles { try await leaveOldFullFiles(fixture) }

            await fixture.phone.keepPrivateCopy(of: fixture.home.id)

            try await assertANewDeviceHasEverything(fixture)
            XCTAssertEqual(fixture.phone.tasks.map(\.name).sorted(), isOpen ? ["Dishes", "Journal"] : ["Chop wood"])
        }
    }

    /// An old copy this device hasn't downloaded is still only an old copy.
    func testOldFilesThatAreNotDownloadedAreReplaced() async throws {
        let fixture = try await fixture()
        try await leaveOldFullFiles(fixture)
        for name in fixture.fullFiles {
            try FileManager.default.moveItem(at: fixture.file(name), to: fixture.file(".\(name).icloud"))
        }

        await fixture.phone.reconcileShareAfterInvite()

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file(".tasks.json.icloud").path))
        try await assertANewDeviceHasEverything(fixture)
        await fixture.phone.load()
        XCTAssertEqual(fixture.phone.tasks.map(\.name).sorted(), ["Dishes", "Journal"], "The old copy isn't joined later")
    }

    /// A device that never opened the joined home has only its personal
    /// chores. Saving those as the full list would hide the rest elsewhere.
    func testADeviceWithoutTheSharedChoresWritesNoFullFiles() async throws {
        let fixture = try await fixture(joinedHome: true)
        let cabin = try XCTUnwrap(fixture.phone.listHouseholds().last)
        let tablet = try await device(fixture.root.appendingPathComponent("tablet"), cloud: fixture.cloud)
        await tablet.switchHousehold(to: cabin.id)
        try FileManager.default.removeItem(
            at: fixture.root.appendingPathComponent("tablet/households/\(fixture.home.id.uuidString)")
        )

        await tablet.keepPrivateCopy(of: fixture.home.id)

        XCTAssertEqual(fixture.fullFiles, [])
        await fixture.phone.load()
        XCTAssertEqual(fixture.phone.tasks.map(\.name).sorted(), ["Dishes", "Journal"])
    }

    /// The same history belongs in another file once the mirror changes.
    func testUnchangedHistoryIsSavedAgainForAnotherMirror() async throws {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud"), id = UUID()
        let store = TaskStore(directory: root.appendingPathComponent("phone"), cloudDirectory: cloud)
        let history = [TaskCompletion(taskId: UUID(), taskName: "Dishes", xpEarned: 10, householdId: id)]

        await store.saveCompletions(history, mirrors: [id: .privateOnly])
        await store.saveCompletions(history, mirrors: [id: .all])

        let mac = TaskStore(directory: root.appendingPathComponent("mac"), cloudDirectory: cloud)
        let loaded = await mac.loadCompletions(mirrors: [id: .all])
        XCTAssertEqual(loaded.map(\.id), history.map(\.id))
    }
}
