import XCTest
@testable import ADultingHD

/// A backup holds every home the user owns, not only the open one.
final class BackupHomesTests: XCTestCase {
    @MainActor
    func testResetThenImportRestoresBothHomes() async throws {
        let root = try temporaryDirectory()
        let store = TaskStore(directory: root)
        let app = try await twoHomes(store: store)
        let backup = try await export(app)

        try await app.resetAll()
        XCTAssertEqual(app.homesAdded(by: backup).map(\.name), ["Cabin"])
        do {
            try await app.importData(backup, into: app.activeHousehold, adding: [])
            XCTFail("A home the confirmation didn't name must not be added")
        } catch BackupImportError.staleHousehold {}
        try await app.importData(backup, into: app.activeHousehold)
        try await assertBothHomes(app, store: store)

        // The reset recorded the old ids as removed; a relaunch erases those.
        let reloadedStore = TaskStore(directory: root)
        let reloaded = DataStore.isolated(store: reloadedStore)
        await reloaded.load()
        try await assertBothHomes(reloaded, store: reloadedStore)

        // The same file again, then after removing the restored home.
        XCTAssertTrue(reloaded.homesAdded(by: backup).isEmpty)
        try await reloaded.importData(backup, into: reloaded.activeHousehold)
        try await assertBothHomes(reloaded, store: reloadedStore)

        let cabin = try XCTUnwrap(reloaded.householdIndex.households.first { $0.name == "Cabin" })
        try await reloaded.deleteHousehold(cabin.id)
        try await reloaded.importData(backup, into: reloaded.activeHousehold)
        await reloaded.load()
        try await assertBothHomes(reloaded, store: reloadedStore)
    }

    @MainActor
    func testImportOnNewDeviceRestoresBothHomes() async throws {
        let source = try await twoHomes(store: TaskStore(directory: try temporaryDirectory()))
        let backup = try await export(source)
        let store = TaskStore(directory: try temporaryDirectory())
        let app = DataStore.isolated(store: store)
        await app.load()

        try await app.importData(backup, into: app.activeHousehold)
        try await assertBothHomes(app, store: store)
        try await app.importData(backup, into: app.activeHousehold)
        try await assertBothHomes(app, store: store)
    }

    @MainActor
    func testImportOnOriginalDeviceLeavesTheOtherHomeAlone() async throws {
        let store = TaskStore(directory: try temporaryDirectory())
        let app = try await twoHomes(store: store)
        let backup = try await export(app)
        let flat = app.activeHousehold
        let cabin = try XCTUnwrap(app.householdIndex.households.first { $0.name == "Cabin" })
        await app.switchHousehold(to: cabin.id)
        await app.addCustomTask(task("Sweep porch"))
        await app.setSupplyStock("Oil", stock: .out)
        await app.switchHousehold(to: flat.id)

        XCTAssertTrue(app.homesAdded(by: backup).isEmpty)
        try await app.importData(backup, into: app.activeHousehold)

        XCTAssertEqual(app.householdIndex.households.map(\.id), [flat.id, cabin.id])
        let tasks = await store.loadTasks(for: cabin.id, mirror: .all)
        XCTAssertEqual(tasks.map(\.name), ["Chop wood", "Sweep porch"])
        let stock = await store.loadSupplyStock(for: cabin.id, mirror: .all)
        XCTAssertEqual(stock["Oil"], .out)
    }

    @MainActor
    func testFailedIndexSaveListsNoHomeAndCanBeRetried() async throws {
        let source = try await twoHomes(store: TaskStore(directory: try temporaryDirectory()))
        let backup = try await export(source)
        let store = TaskStore(directory: try temporaryDirectory())
        let app = DataStore.isolated(store: store)
        await app.load()

        await store.setFailNextHouseholdIndexSave(true)
        do {
            try await app.importData(backup, into: app.activeHousehold)
            XCTFail("An unlisted home must not report success")
        } catch BackupImportError.saveFailed {}
        XCTAssertEqual(app.householdIndex.households.count, 1)

        try await app.importData(backup, into: app.activeHousehold)
        try await assertBothHomes(app, store: store, firstName: app.activeHousehold.name)
    }

    func testJoinedHomesAreLeftOut() async throws {
        let store = TaskStore(directory: try temporaryDirectory())
        let open = Household.newLocal(name: "Flat", members: [])
        let other = Household.newLocal(name: "Cabin", members: [])
        let joined = Household.newJoined(name: "Theirs", members: [], zoneName: "zone", ownerUserRecordName: "_owner")
        for home in [open, other, joined] {
            await store.saveTasks([task(home.name)], for: home.id, mirror: .all)
        }

        let data = await store.exportBackup(householdId: open.id, mirrors: [:], households: [open, other, joined])
        let backup = try XCTUnwrap(TaskStore.decodeBackup(try XCTUnwrap(data)))

        XCTAssertEqual(backup.householdName, "Flat")
        XCTAssertEqual(backup.otherHouseholds?.map(\.name), ["Cabin"])
        XCTAssertEqual(backup.otherHouseholds?.first?.tasks.map(\.name), ["Cabin"])
        // Only a restore through DataStore can list the other homes.
        let imported = await store.importBackup(from: try XCTUnwrap(data), householdId: open.id, mirrors: [:])
        XCTAssertFalse(imported)
    }

    func testAHomeThatCannotBeReadStopsTheExport() async throws {
        let local = try temporaryDirectory()
        let cloud = try temporaryDirectory()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let open = Household.newLocal(name: "Flat", members: [])
        let other = Household.newLocal(name: "Cabin", members: [])
        await store.saveTasks([task("Dishes")], for: open.id, mirror: .all)
        let folder = cloud.appendingPathComponent("households/\(other.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func export(_ mirrors: [UUID: TaskMirror] = [:]) async -> Data? {
            await store.exportBackup(householdId: open.id, mirrors: mirrors, households: [open, other])
        }

        let notArrived = await export()
        XCTAssertNil(notArrived)
        let placeholder = folder.appendingPathComponent(".tasks.json.icloud")
        try Data().write(to: placeholder)
        let downloading = await export()
        XCTAssertNil(downloading)

        try FileManager.default.removeItem(at: placeholder)
        let file = folder.appendingPathComponent("tasks.json")
        try Data("not json".utf8).write(to: file)
        let damaged = await export()
        XCTAssertNil(damaged)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([task("Chop wood")]).write(to: file)
        let arrived = await export()
        let backup = try XCTUnwrap(TaskStore.decodeBackup(try XCTUnwrap(arrived)))
        XCTAssertEqual(backup.otherHouseholds?.first?.tasks.map(\.name), ["Chop wood"])
        // A shared home's chores reach this device only once it is opened.
        let neverOpened = await export([other.id: .privateOnly])
        XCTAssertNil(neverOpened)

        // Until iCloud says which homes there are, some may be missing.
        await store.beginCloudReconciliation()
        let unreconciled = await export()
        XCTAssertNil(unreconciled)
        await store.finishCloudReconciliationIfRemoteEmpty()
        let reconciled = await export()
        XCTAssertNotNil(reconciled)
    }

    func testOnlyAHomeWithNoReadableCopyStopsTheExport() async throws {
        let local = try temporaryDirectory()
        let cloud = try temporaryDirectory()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let home = Household.newLocal(name: "Flat", members: [])
        await store.saveTasks([], for: home.id, mirror: .all)
        let file = "households/\(home.id)/tasks.json"
        try Data("not json".utf8).write(to: cloud.appendingPathComponent(file))

        let readable = await store.exportBackup(householdId: home.id, mirrors: [:], households: [home])
        XCTAssertNotNil(readable)

        // A shared home's chores are only in the local copy.
        try Data("not json".utf8).write(to: local.appendingPathComponent(file))
        var journal = task("Journal")
        journal.isPersonal = true
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([journal]).write(to: cloud.appendingPathComponent("households/\(home.id)/private_tasks.json"))
        let shared = await store.exportBackup(
            householdId: home.id, mirrors: [home.id: .privateOnly], households: [home]
        )
        XCTAssertNil(shared)
    }

    func testBackupWithoutOtherHomesStillImports() async throws {
        let home = UUID()
        let old = TaskStore.AppBackup(
            version: 1, exported: "2026-02-01T12:00:00Z",
            tasks: [task("Dishes")], profile: UserProfile(), completions: []
        )
        let data = try encoded(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("otherHouseholds"))

        let store = TaskStore(directory: try temporaryDirectory())
        let imported = await store.importBackup(from: data, householdId: home, mirrors: [home: .all])

        XCTAssertTrue(imported)
        let tasks = await store.loadTasks(for: home, mirror: .all)
        XCTAssertEqual(tasks.map(\.name), ["Dishes"])
    }

    func testDuplicateIdsInOtherHomesAreRejectedBeforeAnyWrite() async throws {
        let chore = task("Chop wood")
        func home(_ tasks: [HouseholdTask], id: UUID = UUID()) -> TaskStore.HouseholdBackup {
            TaskStore.HouseholdBackup(id: id, name: "Cabin", tasks: tasks, supplyStock: [:])
        }
        let source = UUID()
        let twice = UUID()
        let invalid = [
            [home([chore, chore])],
            [home([], id: twice), home([], id: twice)],
            [home([], id: source)],
        ]
        let root = try temporaryDirectory()
        let store = TaskStore(directory: root)
        for others in invalid {
            let backup = TaskStore.AppBackup(
                version: 1, exported: "2026-02-01T12:00:00Z", tasks: [], profile: UserProfile(),
                completions: [], householdId: source, otherHouseholds: others
            )
            XCTAssertNil(TaskStore.decodeBackup(try encoded(backup)))
            do {
                try await store.importBackup(
                    backup, householdId: UUID(), mirrors: [:],
                    homes: BackupHomePlan(others, open: nil, listed: [], removed: [])
                )
                XCTFail("Duplicate ids must be rejected")
            } catch BackupImportError.invalidFile {}
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testPlanSkipsRemovedIdsAndFindsAnEarlierRestore() {
        let source = UUID()
        let home = TaskStore.HouseholdBackup(id: source, name: "Cabin", tasks: [], supplyStock: [:])
        let first = BackupHomePlan.restoredID(for: source)
        let second = BackupHomePlan.restoredID(for: source, attempt: 2)

        XCTAssertTrue(BackupHomePlan([home], open: nil, listed: [source], removed: []).added.isEmpty)
        XCTAssertEqual(BackupHomePlan([home], open: nil, listed: [], removed: []).added.map(\.id), [first])
        XCTAssertEqual(BackupHomePlan([home], open: nil, listed: [], removed: [source, first]).added.map(\.id), [second])
        let again = BackupHomePlan([home], open: nil, listed: [second], removed: [source, first])
        XCTAssertTrue(again.added.isEmpty)
        XCTAssertEqual(again.completionHomeIDs, [source: second])
    }

    /// A file holding a home and an earlier restore of it keeps them apart,
    /// even when the id the first would take has been removed.
    func testPlanNeverGivesTwoHomesOneId() {
        let source = UUID()
        let first = BackupHomePlan.restoredID(for: source)
        let homes = [source, first].map {
            TaskStore.HouseholdBackup(id: $0, name: "Cabin", tasks: [], supplyStock: [:])
        }

        let plan = BackupHomePlan(homes, open: nil, listed: [], removed: [first])

        XCTAssertEqual(Set(plan.added.map(\.id)).count, 2)
        let again = BackupHomePlan(homes, open: nil, listed: Set(plan.added.map(\.id)), removed: [first])
        XCTAssertTrue(again.added.isEmpty)
        XCTAssertEqual(again.completionHomeIDs, plan.completionHomeIDs)

        // Removing one of the two brings back only that one.
        let kept = plan.added[1].id
        let afterRemoval = BackupHomePlan(homes, open: nil, listed: [kept], removed: [first, plan.added[0].id])
        XCTAssertEqual(afterRemoval.completionHomeIDs[first], kept)
        XCTAssertEqual(afterRemoval.added.count, 1)
        XCTAssertEqual(afterRemoval.added.first?.id, afterRemoval.completionHomeIDs[source])
    }

    /// The home open at export may be an earlier restore of another home in
    /// the file, whose id that one would otherwise take.
    func testPlanKeepsAHomeApartFromItsOpenRestore() {
        let source = UUID()
        let open = BackupHomePlan.restoredID(for: source)
        let home = TaskStore.HouseholdBackup(id: source, name: "Cabin", tasks: [], supplyStock: [:])

        let plan = BackupHomePlan([home], open: open, listed: [open], removed: [])

        let id = BackupHomePlan.restoredID(for: source, attempt: 2)
        XCTAssertEqual(plan.added.map(\.id), [id])
        XCTAssertEqual(plan.completionHomeIDs, [source: id])
    }

    func testDamagedHistoryStopsTheExport() async throws {
        let local = try temporaryDirectory()
        let cloud = try temporaryDirectory()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let home = Household.newLocal(name: "Flat", members: [])
        await store.saveTasks([task("Dishes")], for: home.id, mirror: .all)
        await store.saveCompletions(
            [TestFixtures.completion(householdId: home.id), TestFixtures.completion()], mirrors: [home.id: .all]
        )
        func export() async -> Data? {
            await store.exportBackup(householdId: home.id, mirrors: [home.id: .all], households: [home])
        }

        for file in ["households/\(home.id)/completions.json", "completions.json"] {
            let copies = [local, cloud].map { $0.appendingPathComponent(file) }
            let saved = try Data(contentsOf: copies[0])
            try Data("not json".utf8).write(to: copies[0])
            let readable = await export()
            XCTAssertNotNil(readable, "\(file) is still readable in iCloud")
            try Data("not json".utf8).write(to: copies[1])
            let damaged = await export()
            XCTAssertNil(damaged, "\(file) has no readable copy")
            for copy in copies { try saved.write(to: copy) }
        }
        let restored = await export()
        XCTAssertNotNil(restored)

        // The shared file may hold history from before homes had their own.
        for copy in [local, cloud] { try FileManager.default.removeItem(at: copy.appendingPathComponent("completions.json")) }
        try Data().write(to: cloud.appendingPathComponent(".completions.json.icloud"))
        let downloading = await export()
        XCTAssertNil(downloading)
    }

    // MARK: - Helpers

    private func task(_ name: String, supplies: [String] = []) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: supplies, isActive: true
        )
    }

    private func encoded(_ backup: TaskStore.AppBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    /// "Flat" (open) with Dishes, and "Cabin" with Chop wood, each completed
    /// once and with a supply marked.
    @MainActor
    private func twoHomes(store: TaskStore) async throws -> DataStore {
        let app = DataStore.isolated(store: store)
        await app.load()
        let flat = app.activeHousehold.id
        await app.renameHousehold(flat, to: "Flat")
        let dishes = task("Dishes", supplies: ["Soap"])
        await app.addCustomTask(dishes)
        await app.completeTask(dishes)
        await app.setSupplyStock("Soap", stock: .out)
        await app.createHousehold(name: "Cabin")
        let wood = task("Chop wood", supplies: ["Oil"])
        await app.addCustomTask(wood)
        await app.completeTask(wood)
        await app.setSupplyStock("Oil", stock: .low)
        await app.switchHousehold(to: flat)
        return app
    }

    @MainActor
    private func export(_ app: DataStore) async throws -> TaskStore.AppBackup {
        let data = await app.exportData()
        return try XCTUnwrap(TaskStore.decodeBackup(try XCTUnwrap(data)))
    }

    /// Exactly the two homes of `twoHomes`, each with its chore, supply level
    /// and history.
    @MainActor
    private func assertBothHomes(
        _ app: DataStore, store: TaskStore, firstName: String = "Flat",
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let homes = app.householdIndex.households
        XCTAssertEqual(homes.map(\.name), [firstName, "Cabin"], file: file, line: line)
        XCTAssertEqual(app.completions.count, 2, file: file, line: line)
        for (home, chore, supply, level) in [
            (homes.first, "Dishes", "Soap", SupplyStock.out), (homes.last, "Chop wood", "Oil", .low)
        ] {
            let id = try XCTUnwrap(home?.id, file: file, line: line)
            let tasks = await store.loadTasks(for: id, mirror: .all)
            XCTAssertEqual(tasks.map(\.name), [chore], file: file, line: line)
            let stock = await store.loadSupplyStock(for: id, mirror: .all)
            XCTAssertEqual(stock, [supply: level], file: file, line: line)
            XCTAssertEqual(
                app.completions.filter { $0.householdId == id }.map(\.taskName), [chore], file: file, line: line
            )
        }
    }
}
