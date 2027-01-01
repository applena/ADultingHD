import XCTest
@testable import ADultingHD

/// A shared household's tasks reach the user's other devices through CloudKit
/// only; iCloud Documents carries just its private tasks (#110 step 2).
final class TaskMirrorTests: XCTestCase {
    private func makeTask(_ name: String, personal: Bool = false, supplies: [String] = []) -> HouseholdTask {
        var task = HouseholdTask(id: UUID(), name: name, description: "", room: nil, frequency: .weekly,
                                 estimatedMinutes: 10, difficulty: .easy, supplies: supplies, isActive: true)
        task.isPersonal = personal
        return task
    }

    private func stores() throws -> (TaskStore, local: URL, cloud: URL) {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        return (TaskStore(directory: local, cloudDirectory: cloud), local, cloud)
    }

    private func file(_ name: String, in root: URL, household: UUID) -> URL {
        root.appendingPathComponent("households/\(household.uuidString)/\(name)")
    }

    private func names(_ tasks: [HouseholdTask]) -> Set<String> { Set(tasks.map(\.name)) }

    private func touch(_ url: URL, secondsAgo: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-secondsAgo)],
                                              ofItemAtPath: url.path)
    }

    func testASharedHouseholdMirrorsOnlyItsPrivateTasksUnderTheirOwnName() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        let dishes = makeTask("Dishes")
        let journal = makeTask("Journal", personal: true)
        let marked = makeTask("Gift shopping", personal: true)

        await store.saveTasks([dishes, journal, marked], for: id, mirror: .privateOnly)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let mirrored = try decoder.decode([HouseholdTask].self,
                                          from: Data(contentsOf: file("private_tasks.json", in: cloud, household: id)))
        XCTAssertEqual(names(mirrored), ["Journal", "Gift shopping"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("private_task_planning.json", in: cloud, household: id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("tasks.json", in: cloud, household: id).path),
                       "The full iCloud copy is not written for a shared household")
        let saved = try decoder.decode([HouseholdTask].self,
                                       from: Data(contentsOf: file("tasks.json", in: local, household: id)))
        XCTAssertEqual(saved.count, 3, "The local copy keeps every task")
    }

    func testAStaleFullICloudCopyCannotBringBackASharedTask() async throws {
        let (store, _, cloud) = try stores()
        let id = UUID()
        let dishes = makeTask("Dishes")
        let deleted = makeTask("Deleted through CloudKit")
        // Before sharing, iCloud held the full list.
        await store.saveTasks([dishes, deleted], for: id, mirror: .all)
        await store.saveTasks([dishes], for: id, mirror: .privateOnly)
        try touch(file("tasks.json", in: cloud, household: id), secondsAgo: -60)

        let loaded = await store.loadTasks(for: id, mirror: .privateOnly)

        XCTAssertEqual(names(loaded), ["Dishes"])
    }

    func testPrivateTasksFollowTheNewerPrivateCopy() async throws {
        let (device, local, cloud) = try stores()
        let id = UUID()
        let dishes = makeTask("Dishes")
        let journal = makeTask("Journal", personal: true)
        let removedElsewhere = makeTask("Stretch", personal: true)
        await device.saveTasks([dishes, journal, removedElsewhere], for: id, mirror: .privateOnly)
        try touch(file("tasks.json", in: local, household: id), secondsAgo: 120)

        // The user's other device adds one private task and deletes another.
        let other = TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("other"),
                              cloudDirectory: cloud)
        let added = makeTask("Read", personal: true)
        await other.saveTasks([journal, added], for: id, mirror: .privateOnly)

        let loaded = await device.loadTasks(for: id, mirror: .privateOnly)

        XCTAssertEqual(names(loaded), ["Dishes", "Journal", "Read"])
    }

    func testANewerLocalCopyKeepsItsOwnPrivateTasks() async throws {
        let (store, _, cloud) = try stores()
        let id = UUID()
        let journal = makeTask("Journal", personal: true)
        await store.saveTasks([makeTask("Dishes"), journal], for: id, mirror: .privateOnly)
        try touch(file("private_tasks.json", in: cloud, household: id), secondsAgo: 120)

        let loaded = await store.loadTasks(for: id, mirror: .privateOnly)

        XCTAssertEqual(names(loaded), ["Dishes", "Journal"])
    }

    func testAnUnsharedLoadNeverTakesThePrivateCopyAsTheWholeList() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        await store.saveTasks([makeTask("Dishes"), makeTask("Journal", personal: true)], for: id,
                              mirror: .privateOnly)
        try touch(file("tasks.json", in: local, household: id), secondsAgo: 120)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("private_tasks.json", in: cloud, household: id).path))

        let loaded = await store.loadTasks(for: id, mirror: .all)

        XCTAssertEqual(names(loaded), ["Dishes", "Journal"])
    }

    /// Device B (same Apple ID) still has "Journal" as a shared task when
    /// device A makes it personal. B's CloudKit pull then removes it as a
    /// deleted shared task. B's save changes its local file but not its
    /// private tasks, so A's newer private copy must survive it, and B's
    /// next load must bring "Journal" back as personal.
    func testASaveWithUnchangedPrivateTasksKeepsANewerPrivateCopy() async throws {
        let (deviceB, local, cloud) = try stores()
        let id = UUID()
        let dishes = makeTask("Dishes")
        var journal = makeTask("Journal")
        await deviceB.saveTasks([dishes, journal], for: id, mirror: .privateOnly)
        try touch(file("tasks.json", in: local, household: id), secondsAgo: 120)
        try touch(file("task_planning.json", in: local, household: id), secondsAgo: 120)

        let deviceA = TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("a"),
                                cloudDirectory: cloud)
        journal.isPersonal = true
        await deviceA.saveTasks([dishes, journal], for: id, mirror: .privateOnly)

        // B's pull removed the task; B saves.
        await deviceB.saveTasks([dishes], for: id, mirror: .privateOnly)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let mirrored = try decoder.decode([HouseholdTask].self,
                                          from: Data(contentsOf: file("private_tasks.json", in: cloud, household: id)))
        XCTAssertEqual(names(mirrored), ["Journal"], "B's stale private list did not replace A's")
        let loaded = await deviceB.loadTasks(for: id, mirror: .privateOnly)
        XCTAssertEqual(names(loaded), ["Dishes", "Journal"])
        XCTAssertEqual(loaded.first { $0.id == journal.id }?.isPersonal, true)
    }

    func testASaveThatChangesPrivateTasksStillReplacesTheICloudCopy() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        let journal = makeTask("Journal", personal: true)
        await store.saveTasks([journal], for: id, mirror: .privateOnly)
        try touch(file("tasks.json", in: local, household: id), secondsAgo: 120)

        let read = makeTask("Read", personal: true)
        await store.saveTasks([journal, read], for: id, mirror: .privateOnly)

        let loaded = await TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("other"),
                                     cloudDirectory: cloud).loadTasks(for: id, mirror: .privateOnly)
        XCTAssertEqual(names(loaded), ["Journal", "Read"])
    }

    /// The other device made a shared task personal before this one loaded
    /// it: the newer private copy wins over the local shared copy.
    func testANewerPrivateCopyWinsOverASharedLocalCopy() async throws {
        let (device, local, cloud) = try stores()
        let id = UUID()
        var journal = makeTask("Journal")
        await device.saveTasks([journal], for: id, mirror: .privateOnly)
        try touch(file("tasks.json", in: local, household: id), secondsAgo: 120)

        journal.isPersonal = true
        await TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("other"), cloudDirectory: cloud)
            .saveTasks([journal], for: id, mirror: .privateOnly)

        let loaded = await device.loadTasks(for: id, mirror: .privateOnly)
        XCTAssertEqual(loaded.map(\.isPersonal), [true])
    }

    func testOnlyCloudBackedHouseholdsNarrowTheMirror() {
        var household = Household.newLocal(name: "Home", members: [], zoneName: ZoneName.household)
        XCTAssertEqual(household.taskMirror, .all)
        household.shareRecordName = "share"
        XCTAssertEqual(household.taskMirror, .privateOnly)
    }

    // MARK: - Supply Stock Mirror

    func testASharedHouseholdMirrorsOnlyPersonalOnlySupplyStockUnderItsOwnName() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        let stock: [String: SupplyStock] = [
            "Dish soap": .low,
            "Sponges": .out,
            "Journal ink": .low
        ]
        // "Sponges" is referenced by both a shared and a personal task, so it
        // is a shared supply and stays off iCloud Documents.
        await store.saveSupplyStock(stock, for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap", "Sponges"])

        let mirrored = try JSONDecoder().decode(
            [String: SupplyStock].self,
            from: Data(contentsOf: file("private_supply_stock.json", in: cloud, household: id))
        )
        XCTAssertEqual(mirrored, ["Journal ink": .low])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("supply_stock.json", in: cloud, household: id).path),
                       "The full iCloud supply stock copy is not written for a shared household")
        let saved = try JSONDecoder().decode(
            [String: SupplyStock].self,
            from: Data(contentsOf: file("supply_stock.json", in: local, household: id))
        )
        XCTAssertEqual(saved, stock, "The local copy keeps every supply")
    }

    func testAStaleFullICloudSupplyStockCopyCannotUndoACloudKitAppliedLevel() async throws {
        let (store, _, cloud) = try stores()
        let id = UUID()
        // Before sharing, iCloud held the whole-file copy.
        await store.saveSupplyStock(["Dish soap": .inStock], for: id, mirror: .all)
        // CloudKit updates the shared supply after sharing starts.
        await store.saveSupplyStock(["Dish soap": .low], for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap"])
        try touch(file("supply_stock.json", in: cloud, household: id), secondsAgo: -60)

        let loaded = await store.loadSupplyStock(for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap"])

        XCTAssertEqual(loaded, ["Dish soap": .low])
    }

    func testPersonalOnlySupplyStockFollowsTheNewerPrivateCopy() async throws {
        let (device, local, cloud) = try stores()
        let id = UUID()
        await device.saveSupplyStock(
            ["Dish soap": .low, "Journal ink": .inStock, "Old ink": .low],
            for: id,
            mirror: .privateOnly,
            sharedSupplies: ["Dish soap"]
        )
        try touch(file("supply_stock.json", in: local, household: id), secondsAgo: 120)

        let other = TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("other"),
                              cloudDirectory: cloud)
        await other.saveSupplyStock(
            ["Dish soap": .inStock, "Journal ink": .out, "New pen": .low],
            for: id,
            mirror: .privateOnly,
            sharedSupplies: ["Dish soap"]
        )

        let loaded = await device.loadSupplyStock(for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap"])

        XCTAssertEqual(loaded, ["Dish soap": .low, "Journal ink": .out, "New pen": .low])
    }

    func testAnUnsharedHouseholdMirrorsWholeSupplyStockAndIgnoresPrivateCopy() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        await store.saveSupplyStock(["Dish soap": .low, "Journal ink": .inStock], for: id, mirror: .all)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("supply_stock.json", in: cloud, household: id).path))

        // Another device writes a newer partial private copy.
        let other = TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("other"),
                              cloudDirectory: cloud)
        try touch(file("supply_stock.json", in: local, household: id), secondsAgo: 120)
        try touch(file("supply_stock.json", in: cloud, household: id), secondsAgo: 120)
        await other.saveSupplyStock(["Dish soap": .inStock, "Journal ink": .out],
                                    for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("private_supply_stock.json", in: cloud, household: id).path))

        // A device that still treats the household as unshared must not load
        // private_supply_stock.json as the whole map.
        let loaded = await store.loadSupplyStock(for: id, mirror: .all)
        XCTAssertEqual(loaded, ["Dish soap": .low, "Journal ink": .inStock])
    }

    func testUpgradeWithOnlyLegacySupplyStockLoadsOnceThenWritesPrivateCopy() async throws {
        let (store, _, cloud) = try stores()
        let id = UUID()
        let legacyURL = file("supply_stock.json", in: cloud, household: id)
        try FileManager.default.createDirectory(at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(["Dish soap": SupplyStock.low, "Journal ink": SupplyStock.out]).write(to: legacyURL)

        // First cloud-backed load before private_supply_stock.json exists reads legacy once.
        let upgraded = await store.loadSupplyStock(for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap"])
        XCTAssertEqual(upgraded, ["Dish soap": .low, "Journal ink": .out])

        // Next `.privateOnly` save writes the private copy.
        await store.saveSupplyStock(
            ["Dish soap": .out, "Journal ink": .out],
            for: id,
            mirror: .privateOnly,
            sharedSupplies: ["Dish soap"]
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("private_supply_stock.json", in: cloud, household: id).path))

        // A stale legacy copy touched to be newer cannot override subsequent loads.
        try touch(legacyURL, secondsAgo: -60)
        let reloaded = await store.loadSupplyStock(for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap"])
        XCTAssertEqual(reloaded, ["Dish soap": .out, "Journal ink": .out])
    }

    func testASaveWithUnchangedPersonalSupplyStockKeepsANewerPrivateCopy() async throws {
        let (deviceB, local, cloud) = try stores()
        let id = UUID()
        await deviceB.saveSupplyStock(
            ["Dish soap": .inStock, "Journal ink": .inStock],
            for: id,
            mirror: .privateOnly,
            sharedSupplies: ["Dish soap"]
        )
        try touch(file("supply_stock.json", in: local, household: id), secondsAgo: 120)

        let deviceA = TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("a"),
                                cloudDirectory: cloud)
        await deviceA.saveSupplyStock(
            ["Dish soap": .inStock, "Journal ink": .out],
            for: id,
            mirror: .privateOnly,
            sharedSupplies: ["Dish soap"]
        )

        // Device B applies a CloudKit shared-supply update without changing personal supplies.
        await deviceB.saveSupplyStock(
            ["Dish soap": .low, "Journal ink": .inStock],
            for: id,
            mirror: .privateOnly,
            sharedSupplies: ["Dish soap"]
        )

        let mirrored = try JSONDecoder().decode(
            [String: SupplyStock].self,
            from: Data(contentsOf: file("private_supply_stock.json", in: cloud, household: id))
        )
        XCTAssertEqual(mirrored, ["Journal ink": .out], "B's stale personal stock did not replace A's")
        let loaded = await deviceB.loadSupplyStock(for: id, mirror: .privateOnly, sharedSupplies: ["Dish soap"])
        XCTAssertEqual(loaded, ["Dish soap": .low, "Journal ink": .out])
    }

    func testReliableWorkspaceSaveWithPrivateOnlyMirrorsOnlyPersonalSupplyStock() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        let shared = makeTask("Dishes", supplies: ["Dish soap"])
        let personal = makeTask("Journal", personal: true, supplies: ["Journal ink"])
        let stock: [String: SupplyStock] = ["Dish soap": .low, "Journal ink": .out]

        try await store.saveWorkspaceReliably(tasks: [shared, personal], supplyStock: stock, for: id, mirror: .privateOnly)

        let localSaved = try JSONDecoder().decode(
            [String: SupplyStock].self,
            from: Data(contentsOf: file("supply_stock.json", in: local, household: id))
        )
        XCTAssertEqual(localSaved, stock)
        let privateMirrored = try JSONDecoder().decode(
            [String: SupplyStock].self,
            from: Data(contentsOf: file("private_supply_stock.json", in: cloud, household: id))
        )
        XCTAssertEqual(privateMirrored, ["Journal ink": .out])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("supply_stock.json", in: cloud, household: id).path))
    }

    @MainActor
    func testDataStoreReloadAfterCloudKitPullKeepsSharedSupplyLevelOverStaleICloudCopy() async throws {
        let (store, _, cloud) = try stores()
        let defaults = UserDefaults(suiteName: "TaskMirrorTests.\(UUID().uuidString)")!
        let profile = UserProfile(name: "Alex")
        var household = Household.newLocal(name: "Shared Home", members: [profile])
        household.shareRecordName = "share-record"
        let sharedTask = makeTask("Dishes", supplies: ["Dish soap"])
        let personalTask = makeTask("Journal", personal: true, supplies: ["Journal ink"])

        await store.saveProfile(profile)
        await store.saveHouseholdIndex(HouseholdIndex(
            households: [household],
            activeHouseholdId: household.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        // Pre-sharing legacy whole-file iCloud copy.
        await store.saveTasks([sharedTask, personalTask], for: household.id, mirror: .all)
        await store.saveSupplyStock(["Dish soap": .inStock, "Journal ink": .inStock], for: household.id, mirror: .all)

        let dataStore = DataStore(store: store, defaults: defaults)
        await dataStore.load()
        XCTAssertEqual(dataStore.supplyStock["Dish soap"], .inStock)

        // CloudKit pull updates the shared supply to .low.
        let payload = CloudKitPayload(
            tasks: [sharedTask],
            completions: [],
            profiles: [profile],
            inviterName: nil,
            supplyStock: ["Dish soap": .low]
        )
        await dataStore.applyCloudKitPayloadWhileSerialized(payload, for: household)
        XCTAssertEqual(dataStore.supplyStock["Dish soap"], .low)

        // A stale full iCloud supply_stock.json arrives with a newer timestamp.
        try touch(file("supply_stock.json", in: cloud, household: household.id), secondsAgo: -60)

        // Reload (as triggered by .dataDidSync) must keep the CloudKit-applied level.
        await dataStore.load()
        XCTAssertEqual(dataStore.supplyStock["Dish soap"], .low)
        XCTAssertEqual(dataStore.supplyStock["Journal ink"], .inStock)
    }

    // MARK: - Forced supply stock mirror

    private func privateStock(in cloud: URL, household: UUID) throws -> [String: SupplyStock] {
        try JSONDecoder().decode(
            [String: SupplyStock].self,
            from: Data(contentsOf: file("private_supply_stock.json", in: cloud, household: household))
        )
    }

    /// Dates the local stock older than the private iCloud copy, as after
    /// another device on this Apple ID wrote that copy.
    private func makePrivateStockCopyNewer(local: URL, cloud: URL, household: UUID) throws {
        try touch(file("supply_stock.json", in: local, household: household), secondsAgo: 200)
        try touch(file("private_supply_stock.json", in: cloud, household: household), secondsAgo: 100)
    }

    @MainActor
    private func sharedHousehold(
        tasks: [HouseholdTask], stock: [String: SupplyStock]
    ) async throws -> (DataStore, Household, local: URL, cloud: URL) {
        let (store, local, cloud) = try stores()
        let profile = UserProfile(name: "Alex")
        var household = Household.newLocal(name: "Shared Home", members: [profile])
        household.shareRecordName = "share-record"
        await store.saveProfile(profile)
        await store.saveHouseholdIndex(HouseholdIndex(
            households: [household],
            activeHouseholdId: household.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        await store.saveTasks(tasks, for: household.id, mirror: .privateOnly)
        await store.saveSupplyStock(stock, for: household.id, mirror: .privateOnly,
                                    sharedSupplies: DataStore.sharedSupplyNames(in: tasks))
        let dataStore = DataStore(store: store, defaults: try freshPreferences(), widgetDefaults: nil)
        await dataStore.load()
        try makePrivateStockCopyNewer(local: local, cloud: cloud, household: household.id)
        return (dataStore, household, local, cloud)
    }

    @MainActor
    func testTaskChangesThatMoveSharedSuppliesReplaceANewerPrivateStockCopy() async throws {
        let dishes = makeTask("Dishes", supplies: ["Dish soap"])
        let journal = makeTask("Journal", personal: true, supplies: ["Journal ink"])
        let stock: [String: SupplyStock] = ["Dish soap": .low, "Journal ink": .out]
        var madePersonal = dishes
        madePersonal.isPersonal = true
        var suppliesRemoved = dishes
        suppliesRemoved.supplies = []
        var madeShared = journal
        madeShared.isPersonal = false
        let added = makeTask("Letters", supplies: ["Journal ink"])

        let cases: [(name: String, change: @MainActor (DataStore) async -> Void, expected: [String: SupplyStock])] = [
            ("make personal", { await $0.updateTask(madePersonal) }, stock),
            ("edit shared supplies", { await $0.updateTask(suppliesRemoved) }, stock),
            ("delete", { await $0.deleteTask(dishes) }, stock),
            ("make shared", { await $0.updateTask(madeShared) }, [:]),
            ("add", { await $0.addCustomTask(added) }, [:])
        ]
        for (name, change, expected) in cases {
            let (dataStore, household, _, cloud) = try await sharedHousehold(tasks: [dishes, journal], stock: stock)

            await change(dataStore)

            XCTAssertEqual(try privateStock(in: cloud, household: household.id), expected, name)
            await dataStore.load()
            XCTAssertEqual(dataStore.supplyStock, stock, name)
        }
    }

    @MainActor
    func testATaskChangeKeepsPersonalLevelsAnotherDeviceSet() async throws {
        let dishes = makeTask("Dishes", supplies: ["Dish soap"])
        let journal = makeTask("Journal", personal: true, supplies: ["Journal ink"])
        let (dataStore, household, _, cloud) = try await sharedHousehold(
            tasks: [dishes, journal], stock: ["Dish soap": .low, "Journal ink": .inStock]
        )
        let privateURL = file("private_supply_stock.json", in: cloud, household: household.id)
        try JSONEncoder().encode(["Journal ink": SupplyStock.out]).write(to: privateURL)
        try touch(privateURL, secondsAgo: 100)
        var madePersonal = dishes
        madePersonal.isPersonal = true

        await dataStore.updateTask(madePersonal)

        var expected: [String: SupplyStock] = ["Dish soap": .low, "Journal ink": .out]
        XCTAssertEqual(try privateStock(in: cloud, household: household.id), expected)

        // A later save, before any reload, must not write the stale level back.
        await dataStore.setSupplyStock("Dish soap", stock: .inStock)
        expected["Dish soap"] = .inStock
        XCTAssertEqual(try privateStock(in: cloud, household: household.id), expected)
        await dataStore.load()
        XCTAssertEqual(dataStore.supplyStock, expected)
    }

    func testImportingABackupReplacesANewerPrivateStockCopy() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        let stock: [String: SupplyStock] = ["Journal ink": .low]
        await store.saveSupplyStock(stock, for: id, mirror: .privateOnly)
        try JSONEncoder().encode(["Journal ink": SupplyStock.out])
            .write(to: file("private_supply_stock.json", in: cloud, household: id))
        try makePrivateStockCopyNewer(local: local, cloud: cloud, household: id)
        let backup = TaskStore.AppBackup(
            version: TaskStore.AppBackup.currentVersion, exported: "2026-02-01T12:00:00Z",
            tasks: [makeTask("Journal", personal: true, supplies: ["Journal ink"])],
            profile: UserProfile(), completions: [], supplyStock: stock
        )

        try await store.importBackup(backup, householdId: id, mirrors: [id: .privateOnly])

        XCTAssertEqual(try privateStock(in: cloud, household: id), stock)
        let loaded = await store.loadSupplyStock(for: id, mirror: .privateOnly)
        XCTAssertEqual(loaded, stock)
    }

    @MainActor
    func testACloudKitPullKeepsANewerPrivateStockCopyAndCreatesAMissingOne() async throws {
        let dishes = makeTask("Dishes", supplies: ["Dish soap"])
        let journal = makeTask("Journal", personal: true, supplies: ["Journal ink"])
        let (dataStore, household, _, cloud) = try await sharedHousehold(
            tasks: [dishes, journal], stock: ["Dish soap": .inStock, "Journal ink": .inStock]
        )
        let privateURL = file("private_supply_stock.json", in: cloud, household: household.id)
        try JSONEncoder().encode(["Journal ink": SupplyStock.out]).write(to: privateURL)
        try touch(privateURL, secondsAgo: 100)
        // Each pull changes a shared level and the set of shared supplies.
        func pull(adding supply: String, level: SupplyStock) async {
            let payload = CloudKitPayload(
                tasks: [dishes, makeTask("Clean \(supply)", supplies: [supply])],
                completions: [],
                profiles: [dataStore.profile],
                inviterName: nil,
                supplyStock: ["Dish soap": level]
            )
            await dataStore.applyCloudKitPayloadWhileSerialized(payload, for: household)
        }

        await pull(adding: "Sponges", level: .low)

        XCTAssertEqual(dataStore.supplyStock["Dish soap"], .low)
        XCTAssertEqual(try privateStock(in: cloud, household: household.id), ["Journal ink": .out])

        try FileManager.default.removeItem(at: privateURL)
        await pull(adding: "Bleach", level: .out)

        XCTAssertEqual(try privateStock(in: cloud, household: household.id), ["Journal ink": .out],
                       "The first pull took in the level the other device set")
    }
}
