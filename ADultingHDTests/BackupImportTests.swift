import CloudKit
import XCTest
@testable import ADultingHD

final class BackupImportTests: XCTestCase {
    private func backup(version: Int = 1, completions: [TaskCompletion] = []) -> TaskStore.AppBackup {
        TaskStore.AppBackup(
            version: version, exported: "2026-02-01T12:00:00Z",
            tasks: [taskCatalog[0].toHouseholdTask()], profile: UserProfile(), completions: completions
        )
    }

    func testUnsupportedVersionsNeverReachConfirmationOrStorage() async throws {
        let root = try temporaryDirectory()
        let store = TaskStore(directory: root)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for version in [-1, 0, 2] {
            let data = try encoder.encode(backup(version: version))
            XCTAssertNil(TaskStore.decodeBackup(data))
            let imported = await store.importBackup(from: data, householdId: UUID(), mirrors: [:])
            XCTAssertFalse(imported)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @MainActor
    func testReadAndRestoreV1ReplacesOnlyTargetTasksAndAllHistory() async throws {
        let root = try temporaryDirectory()
        let store = TaskStore(directory: root)
        let app = DataStore.isolated(store: store)
        await app.load()
        let first = app.activeHousehold
        let otherTask = taskCatalog[1].toHouseholdTask()
        await store.saveTasks([otherTask], for: first.id, mirror: .all)
        await app.createHousehold(name: "Second")
        let target = app.activeHousehold
        let records = [TestFixtures.completion(householdId: first.id), TestFixtures.completion(householdId: target.id)]
        let content = backup(completions: records)
        await store.saveTasks(content.tasks, for: target.id, mirror: .all)
        await store.saveCompletions(records, mirrors: app.householdIndex.taskMirrors)
        let exported = await app.exportData()
        let file = root.appendingPathComponent("backup.json")
        try XCTUnwrap(exported).write(to: file)
        let decoded = try await TaskStore.readBackup(from: file)
        let preview = try XCTUnwrap(decoded)
        XCTAssertEqual(preview.version, 1)
        await store.saveTasks([], for: target.id, mirror: .all)
        await store.saveCompletions([], mirrors: app.householdIndex.taskMirrors)

        try await app.importData(preview, into: target)

        XCTAssertEqual(app.tasks.map(\.id), content.tasks.map(\.id))
        XCTAssertEqual(Set(app.completions.map(\.id)), Set(records.map(\.id)))
        let remaining = await store.loadTasks(for: first.id, mirror: .all)
        XCTAssertEqual(remaining.map(\.id), [otherTask.id])
    }

    @MainActor
    func testSwitchingHouseholdRejectsImportWithoutWritingEitherHome() async throws {
        let store = TaskStore(directory: try temporaryDirectory())
        let app = DataStore.isolated(store: store)
        await app.load()
        let original = app.activeHousehold
        let profileID = app.profile.id
        await app.createHousehold(name: original.name)
        do {
            try await app.importData(backup(completions: [TestFixtures.completion()]), into: original)
            XCTFail("The original household is no longer active")
        } catch BackupImportError.staleHousehold {}
        let profile = await store.loadProfile()
        let history = await store.loadCompletions(mirrors: app.householdIndex.taskMirrors)
        XCTAssertEqual(profile.id, profileID)
        XCTAssertTrue(history.isEmpty)
        for home in app.householdIndex.households {
            let tasks = await store.loadTasks(for: home.id, mirror: home.taskMirror)
            XCTAssertTrue(tasks.isEmpty)
        }
    }

    @MainActor
    func testPartialWriteFailureThrowsAndPublishesSavedChanges() async throws {
        let root = try temporaryDirectory()
        let app = DataStore.isolated(store: TaskStore(directory: root))
        await app.load()
        let target = app.activeHousehold
        let content = backup(completions: [TestFixtures.completion(householdId: target.id)])
        let blocked = root.appendingPathComponent("households/\(target.id)/completions.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        do {
            try await app.importData(content, into: target)
            XCTFail("A failed history write must not report success")
        } catch BackupImportError.saveFailed {}
        XCTAssertEqual(app.tasks.map(\.id), content.tasks.map(\.id))
        XCTAssertEqual(app.profile.id, content.profile.id)
        XCTAssertTrue(app.completions.isEmpty)
    }

    func testLocalWriteFailuresFailTheImportButMirrorFailuresDoNot() async throws {
        let id = UUID()
        let content = backup()
        for name in ["households/\(id)/tasks.json", "households/\(id)/task_planning.json", "profile.json", "completions.json"] {
            let local = try temporaryDirectory()
            try FileManager.default.createDirectory(at: local.appendingPathComponent(name), withIntermediateDirectories: true)
            do {
                try await TaskStore(directory: local).importBackup(content, householdId: id, mirrors: [id: .all])
                XCTFail("Ignored failure writing \(name)")
            } catch BackupImportError.saveFailed {}
        }

        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        try Data().write(to: cloud)
        let store = TaskStore(directory: root, cloudDirectory: cloud)
        try await store.importBackup(content, householdId: id, mirrors: [id: .all])
        let tasks = await store.loadTasks(for: id, mirror: .all)
        XCTAssertEqual(tasks.map(\.id), content.tasks.map(\.id))
    }

    func testRestoreVerifiesCachedHistoryAndClearsCloudOnlyHistory() async throws {
        let local = try temporaryDirectory()
        let cloud = try temporaryDirectory()
        let home = UUID()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let records = [TestFixtures.completion(householdId: home)]
        let history = local.appendingPathComponent("households/\(home)/completions.json")
        await store.saveCompletions(records, mirrors: mirrors)
        try FileManager.default.removeItem(at: history)
        try await store.importBackup(backup(completions: records), householdId: home, mirrors: mirrors)
        XCTAssertTrue(FileManager.default.fileExists(atPath: history.path))
        try FileManager.default.removeItem(at: history)
        try await store.importBackup(backup(), householdId: home, mirrors: mirrors)
        let loaded = await store.loadCompletions(mirrors: mirrors)
        XCTAssertTrue(loaded.isEmpty)
    }

    func testDownloadingHistoryPreventsReplacementBeforeAnyWrites() async throws {
        let local = try temporaryDirectory()
        let cloud = try temporaryDirectory()
        let other = UUID()
        let folder = cloud.appendingPathComponent("households/\(other)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent(".private_completions.json.icloud"))
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        do {
            try await store.importBackup(backup(), householdId: UUID(), mirrors: [other: .privateOnly])
            XCTFail("The pending history would hide the restored history")
        } catch BackupImportError.downloadingHistory {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: local.path).isEmpty)
    }

    func testDecodeAndImportBackupClampsExtremeNumericFields() async throws {
        let home = UUID()
        let maxTask = HouseholdTask(
            id: UUID(), name: "Huge", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: Int.max, difficulty: .hard, supplies: [], isActive: true
        )
        let minTask = HouseholdTask(
            id: UUID(), name: "Negative", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: Int.min, difficulty: .easy, supplies: [], isActive: true
        )
        var extremeProfile = UserProfile()
        extremeProfile.totalXP = Int.max
        extremeProfile.coins = Int.min
        extremeProfile.currentStreak = Int.max
        extremeProfile.longestStreak = -5
        extremeProfile.totalTasksCompleted = Int.max

        let maxCompletion = TaskCompletion(
            id: UUID(), taskId: maxTask.id, taskName: maxTask.name, completedAt: Date(),
            xpEarned: Int.max, streakBonus: Int.min, notes: nil,
            householdId: home, periodBonuses: ["daily": Int.max, "weekly": -10]
        )
        let minCompletion = TaskCompletion(
            id: UUID(), taskId: minTask.id, taskName: minTask.name, completedAt: Date(),
            xpEarned: -1, streakBonus: Int.max, notes: nil,
            householdId: home, periodBonuses: ["monthly": Int.min]
        )

        let rawBackup = TaskStore.AppBackup(
            version: 1, exported: "2026-02-01T12:00:00Z",
            tasks: [maxTask, minTask], profile: extremeProfile, completions: [maxCompletion, minCompletion]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(rawBackup)

        let decoded = try XCTUnwrap(TaskStore.decodeBackup(data))
        XCTAssertEqual(decoded.tasks.first(where: { $0.id == maxTask.id })?.estimatedMinutes, HouseholdTask.maxEstimatedMinutes)
        XCTAssertEqual(decoded.tasks.first(where: { $0.id == minTask.id })?.estimatedMinutes, 0)
        XCTAssertEqual(decoded.profile.totalXP, UserProfile.maxTotalXP)
        XCTAssertEqual(decoded.profile.coins, 0)
        XCTAssertEqual(decoded.profile.currentStreak, UserProfile.maxStreak)
        XCTAssertEqual(decoded.profile.longestStreak, UserProfile.maxStreak)
        XCTAssertEqual(decoded.profile.totalTasksCompleted, UserProfile.maxTasksCompleted)
        let decodedMax = try XCTUnwrap(decoded.completions.first(where: { $0.id == maxCompletion.id }))
        XCTAssertEqual(decodedMax.xpEarned, TaskCompletion.maxXPEarned)
        XCTAssertEqual(decodedMax.streakBonus, 0)
        XCTAssertEqual(decodedMax.periodBonuses, ["daily": TaskCompletion.maxPeriodBonus, "weekly": 0])
        let decodedMin = try XCTUnwrap(decoded.completions.first(where: { $0.id == minCompletion.id }))
        XCTAssertEqual(decodedMin.xpEarned, 0)
        XCTAssertEqual(decodedMin.streakBonus, TaskCompletion.maxStreakBonus)
        XCTAssertEqual(decodedMin.periodBonuses, ["monthly": 0])

        let store = TaskStore(directory: try temporaryDirectory())
        try await store.importBackup(rawBackup, householdId: home, mirrors: [home: .all])
        let loadedTasks = await store.loadTasks(for: home, mirror: .all)
        let loadedProfile = await store.loadProfile()
        let loadedCompletions = await store.loadCompletions(mirrors: [home: .all])

        XCTAssertEqual(loadedTasks.first(where: { $0.id == maxTask.id })?.estimatedMinutes, HouseholdTask.maxEstimatedMinutes)
        XCTAssertEqual(loadedTasks.first(where: { $0.id == minTask.id })?.estimatedMinutes, 0)
        XCTAssertEqual(loadedProfile.totalXP, UserProfile.maxTotalXP)
        XCTAssertEqual(loadedProfile.coins, 0)
        XCTAssertEqual(loadedProfile.currentStreak, UserProfile.maxStreak)
        XCTAssertEqual(loadedProfile.longestStreak, UserProfile.maxStreak)
        XCTAssertEqual(loadedProfile.totalTasksCompleted, UserProfile.maxTasksCompleted)
        XCTAssertEqual(loadedCompletions.first(where: { $0.id == maxCompletion.id })?.xpEarned, TaskCompletion.maxXPEarned)
        XCTAssertEqual(loadedCompletions.first(where: { $0.id == minCompletion.id })?.streakBonus, TaskCompletion.maxStreakBonus)
    }

    // MARK: - CloudKit backup sync

    @MainActor
    private func makeSharedStore(
        owned: FakeRecordDatabase,
        joined: FakeRecordDatabase = FakeRecordDatabase(),
        sharingEnabled: Bool = true,
        directory: URL? = nil
    ) async throws -> DataStore {
        let root = try directory ?? temporaryDirectory()
        let files = TaskStore(directory: root)
        let defaults = TestFixtures.defaults
        let sharingWasEnabled = defaults.bool(forKey: PrefKey.householdSharingEnabled)
        defaults.set(sharingEnabled, forKey: PrefKey.householdSharingEnabled)
        addTeardownBlock { defaults.set(sharingWasEnabled, forKey: PrefKey.householdSharingEnabled) }

        let setup = DataStore.isolated(store: files)
        await setup.load()
        let loadedIndex = await files.loadHouseholdIndex()
        var index = try XCTUnwrap(loadedIndex)
        index.households[0].shareRecordName = "cloudkit.share"
        await files.saveHouseholdIndex(index)

        let sync = CloudKitSync(owned: owned, joined: joined)
        let data = DataStore.isolated(store: files, ckSync: sync)
        await data.load()
        if sharingEnabled {
            await data.pullFromCloudKit()
            await data.waitForCloudPushes()
        }
        return data
    }

    private func sampleTask(_ name: String, isPersonal: Bool = false) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
        task.isPersonal = isPersonal
        return task
    }

    @MainActor
    func testImportingIntoCloudBackedHouseholdQueuesDeletionsAndPushesRestoredRecords() async throws {
        let owned = FakeRecordDatabase()
        let data = try await makeSharedStore(owned: owned)
        let household = data.activeHousehold

        let replacedTask = sampleTask("Old Dishes")
        let switchedTask = sampleTask("Switched Task")
        let oldPersonalTask = sampleTask("Old Journal", isPersonal: true)
        await data.addCustomTask(replacedTask)
        await data.addCustomTask(switchedTask)
        await data.addCustomTask(oldPersonalTask)
        await data.completeTask(replacedTask)
        await data.completeTask(switchedTask)
        await data.completeTask(oldPersonalTask)
        await data.waitForCloudPushes()

        let oldProfileID = data.profile.id
        let replacedCompletion = try XCTUnwrap(data.completions.first { $0.taskId == replacedTask.id })
        let switchedCompletion = try XCTUnwrap(data.completions.first { $0.taskId == switchedTask.id })
        owned.reset()

        let restoredSharedTask = sampleTask("Restored Dishes")
        let restoredPersonalTask = sampleTask("Restored Journal", isPersonal: true)
        var nowPersonalTask = switchedTask
        nowPersonalTask.isPersonal = true
        var nowPersonalCompletion = switchedCompletion
        nowPersonalCompletion.isPersonal = true

        let restoredSharedCompletion = TestFixtures.completion(
            taskId: restoredSharedTask.id,
            taskName: restoredSharedTask.name,
            householdId: household.id
        )
        var restoredPersonalCompletion = TestFixtures.completion(
            taskId: restoredPersonalTask.id,
            taskName: restoredPersonalTask.name,
            householdId: household.id
        )
        restoredPersonalCompletion.isPersonal = true

        var restoredProfile = UserProfile(name: "Restored Member")
        restoredProfile.totalXP = 420
        let restoredBackup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [restoredSharedTask, nowPersonalTask, restoredPersonalTask],
            profile: restoredProfile,
            completions: [restoredSharedCompletion, nowPersonalCompletion, restoredPersonalCompletion]
        )

        try await data.importData(restoredBackup, into: household)
        await data.waitForCloudPushes()

        let deletedIDs = Set(owned.requests.flatMap(\.deleted))
        let expectedDeletions: Set<String> = [
            replacedTask.id.uuidString,
            replacedCompletion.id.uuidString,
            switchedTask.id.uuidString,
            switchedCompletion.id.uuidString,
            oldProfileID.uuidString,
        ]
        XCTAssertEqual(deletedIDs, expectedDeletions)
        XCTAssertFalse(deletedIDs.contains(oldPersonalTask.id.uuidString))

        let savedTasks = owned.savedRecords.filter { $0.recordType == RecordType.task }.map(\.recordID.recordName)
        let savedCompletions = owned.savedRecords.filter { $0.recordType == RecordType.completion }.map(\.recordID.recordName)
        let savedProfiles = owned.savedRecords.filter { $0.recordType == RecordType.profile }
        XCTAssertEqual(savedTasks, [restoredSharedTask.id.uuidString])
        XCTAssertEqual(savedCompletions, [restoredSharedCompletion.id.uuidString])
        XCTAssertEqual(savedProfiles.count, 1)
        XCTAssertEqual(savedProfiles.first?.recordID.recordName, restoredProfile.id.uuidString)

        let syncState = await data.cloudSync.syncState(for: household.id)
        XCTAssertTrue(syncState.pendingDeletions.isEmpty)
    }

    @MainActor
    func testPullAfterBackupImportDoesNotResurrectReplacedSharedTasks() async throws {
        let owned = FakeRecordDatabase()
        let data = try await makeSharedStore(owned: owned, sharingEnabled: false)
        let household = data.activeHousehold
        let zoneID = CKRecordZone.ID(zoneName: household.zoneName)

        let replacedTask = sampleTask("Old Chore")
        await data.addCustomTask(replacedTask)
        await data.completeTask(replacedTask)
        let replacedCompletion = try XCTUnwrap(data.completions.first { $0.taskId == replacedTask.id })
        owned.stored[RecordType.task] = [replacedTask.toCKRecord(zoneID: zoneID)]
        owned.stored[RecordType.completion] = [replacedCompletion.toCKRecord(zoneID: zoneID)]

        let restoredTask = sampleTask("Restored Chore")
        let restoredBackup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [restoredTask],
            profile: data.profile,
            completions: []
        )

        try await data.importData(restoredBackup, into: household)

        // Even before the deletion push lands on the server, pendingDeletions
        // prevents a pull from resurrecting the replaced shared records.
        let pendingBeforePull = await data.cloudSync.syncState(for: household.id).pendingDeletions
        XCTAssertEqual(pendingBeforePull, [replacedTask.id, replacedCompletion.id])

        let pulled = await data.pullFromCloudKit()
        XCTAssertTrue(pulled)
        XCTAssertEqual(data.tasks.map(\.id), [restoredTask.id])
        XCTAssertTrue(data.completions.isEmpty)
    }

    @MainActor
    func testImportingIntoLocalHouseholdIssuesZeroCloudKitOperations() async throws {
        let owned = FakeRecordDatabase()
        let joined = FakeRecordDatabase()
        let defaults = TestFixtures.defaults
        let sharingWasEnabled = defaults.bool(forKey: PrefKey.householdSharingEnabled)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        addTeardownBlock { defaults.set(sharingWasEnabled, forKey: PrefKey.householdSharingEnabled) }

        let store = TaskStore(directory: try temporaryDirectory())
        let sync = CloudKitSync(owned: owned, joined: joined)
        let data = DataStore.isolated(store: store, ckSync: sync)
        await data.load()

        let household = data.activeHousehold
        XCTAssertFalse(household.isCloudBacked)

        let oldTask = sampleTask("Local Old")
        await data.addCustomTask(oldTask)
        await data.completeTask(oldTask)
        await data.waitForCloudPushes()
        owned.reset()
        joined.reset()

        let restoredTask = sampleTask("Local Restored")
        let restoredBackup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [restoredTask],
            profile: data.profile,
            completions: []
        )

        try await data.importData(restoredBackup, into: household)
        await data.waitForCloudPushes()

        XCTAssertTrue(owned.requests.isEmpty)
        XCTAssertTrue(joined.requests.isEmpty)
        let syncState = await data.cloudSync.syncState(for: household.id)
        XCTAssertTrue(syncState.pendingDeletions.isEmpty)
    }

    @MainActor
    func testImportingDifferentProfileIDDeletesOldCloudProfileAndLeavesOneProfile() async throws {
        let owned = FakeRecordDatabase()
        let data = try await makeSharedStore(owned: owned)
        let household = data.activeHousehold
        let zoneID = CKRecordZone.ID(zoneName: household.zoneName)
        let oldProfile = data.profile
        owned.stored[RecordType.profile] = [oldProfile.toCKRecord(zoneID: zoneID)]
        owned.reset()

        var restoredProfile = UserProfile(name: "Restored Owner")
        restoredProfile.totalXP = 300
        let restoredBackup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [],
            profile: restoredProfile,
            completions: []
        )

        try await data.importData(restoredBackup, into: household)
        await data.waitForCloudPushes()

        let deletedIDs = Set(owned.requests.flatMap(\.deleted))
        XCTAssertEqual(deletedIDs, [oldProfile.id.uuidString])

        let savedProfiles = owned.savedRecords.filter { $0.recordType == RecordType.profile }
        XCTAssertEqual(savedProfiles.map(\.recordID.recordName), [restoredProfile.id.uuidString])

        // Applying the pushed deletions and saves to the zone leaves a single
        // profile record for the importing member.
        var zoneProfiles = Dictionary(
            uniqueKeysWithValues: (owned.stored[RecordType.profile] ?? []).map { ($0.recordID.recordName, $0) }
        )
        for id in deletedIDs { zoneProfiles.removeValue(forKey: id) }
        for record in savedProfiles { zoneProfiles[record.recordID.recordName] = record }
        XCTAssertEqual(Array(zoneProfiles.keys), [restoredProfile.id.uuidString])
    }

    @MainActor
    func testPartialWriteFailureOnCloudBackedHouseholdQueuesNoCloudOperations() async throws {
        let root = try temporaryDirectory()
        let owned = FakeRecordDatabase()
        let data = try await makeSharedStore(owned: owned, directory: root)
        let household = data.activeHousehold

        let existingTask = sampleTask("Existing Shared")
        let oldProfileID = data.profile.id
        await data.addCustomTask(existingTask)
        await data.completeTask(existingTask)
        await data.waitForCloudPushes()
        let existingCompletion = try XCTUnwrap(data.completions.first { $0.taskId == existingTask.id })
        owned.reset()

        // Block the completions file so writeTaskFiles succeeds but saveCompletions fails.
        let blocked = root.appendingPathComponent("households/\(household.id)/completions.json")
        try FileManager.default.removeItem(at: blocked)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)

        let restoredTask = sampleTask("Partial Restored")
        let restoredCompletion = TestFixtures.completion(taskId: restoredTask.id, householdId: household.id)
        let restoredProfile = UserProfile(name: "New Profile")
        let restoredBackup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [restoredTask],
            profile: restoredProfile,
            completions: [restoredCompletion]
        )

        do {
            try await data.importData(restoredBackup, into: household)
            XCTFail("Expected partial write failure to throw")
        } catch BackupImportError.saveFailed {}

        await data.waitForCloudPushes()
        XCTAssertTrue(owned.requests.isEmpty)
        let syncStateAfterFailure = await data.cloudSync.syncState(for: household.id)
        XCTAssertTrue(syncStateAfterFailure.pendingDeletions.isEmpty)

        // Unblock and retry: the original pre-failure shared records must still
        // be deleted from CloudKit when the restore succeeds.
        try FileManager.default.removeItem(at: blocked)
        try await data.importData(restoredBackup, into: household)
        await data.waitForCloudPushes()

        let deletedIDs = Set(owned.requests.flatMap(\.deleted))
        XCTAssertEqual(deletedIDs, [
            existingTask.id.uuidString,
            existingCompletion.id.uuidString,
            oldProfileID.uuidString,
        ])
        let savedTasks = owned.savedRecords.filter { $0.recordType == RecordType.task }.map(\.recordID.recordName)
        XCTAssertEqual(savedTasks, [restoredTask.id.uuidString])
        let finalSyncState = await data.cloudSync.syncState(for: household.id)
        XCTAssertTrue(finalSyncState.pendingRestoreBaselineIDs.isEmpty)
        XCTAssertTrue(finalSyncState.pendingRestoreBaselineSupplies.isEmpty)
    }

    @MainActor
    func testImportBackupIntoSharedHouseholdDeletesOrphanedSupplyRecords() async throws {
        let owned = FakeRecordDatabase()
        let data = try await makeSharedStore(owned: owned)
        let household = data.activeHousehold

        let sharedTask = HouseholdTask(
            id: UUID(), name: "Clean tub", description: "", room: "Bath",
            frequency: .weekly, estimatedMinutes: 15, difficulty: .medium,
            supplies: ["Tub scrub", "Sponges"], isActive: true
        )
        await data.addCustomTask(sharedTask)
        await data.setSupplyStock("Tub scrub", stock: .low)
        await data.setSupplyStock("Sponges", stock: .inStock)
        await data.waitForCloudPushes()
        owned.reset()

        var personalVersion = sharedTask
        personalVersion.isPersonal = true
        let remainingShared = HouseholdTask(
            id: UUID(), name: "Wipe sink", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 5, difficulty: .easy,
            supplies: ["Sponges"], isActive: true
        )
        let backup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [personalVersion, remainingShared],
            profile: data.profile,
            completions: []
        )

        try await data.importData(backup, into: household)
        await data.waitForCloudPushes()

        let zoneID = CKRecordZone.ID(zoneName: household.zoneName, ownerName: CKCurrentUserDefaultName)
        let deletedNames = Set(owned.requests.flatMap(\.deleted))
        XCTAssertTrue(deletedNames.contains(SupplyStockRecord.recordID(for: "Tub scrub", zoneID: zoneID).recordName))
        XCTAssertFalse(deletedNames.contains(SupplyStockRecord.recordID(for: "Sponges", zoneID: zoneID).recordName))
    }

    // MARK: - Cross-device restore, rescoping, supply stock, and member replacement

    func testRescopingCompletionsForNewBackupWithUnknownSourceHousehold() {
        let sourceHome = UUID()
        let otherHome = UUID()
        let destHome = UUID()
        let task = sampleTask("Dishes")
        let deletedTaskId = UUID()

        let matching = TestFixtures.completion(taskId: task.id, householdId: sourceHome)
        let deletedTaskCompletion = TestFixtures.completion(taskId: deletedTaskId, householdId: sourceHome)
        let otherHomeCompletion = TestFixtures.completion(taskId: task.id, householdId: otherHome)
        let legacyNilCompletion = TestFixtures.completion(taskId: task.id, householdId: nil)

        let backup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [task],
            profile: UserProfile(),
            completions: [matching, deletedTaskCompletion, otherHomeCompletion, legacyNilCompletion],
            householdId: sourceHome,
            supplyStock: ["Soap": .out]
        )

        let rescoped = TaskStore.rescopingCompletions(
            from: backup,
            destinationHouseholdId: destHome,
            knownHouseholdIds: [destHome]
        )
        let byID = Dictionary(uniqueKeysWithValues: rescoped.map { ($0.id, $0.householdId) })
        XCTAssertEqual(byID[matching.id] ?? nil, destHome)
        XCTAssertEqual(byID[deletedTaskCompletion.id] ?? nil, destHome)
        XCTAssertEqual(byID[otherHomeCompletion.id] ?? nil, otherHome)
        XCTAssertNil(byID[legacyNilCompletion.id] ?? UUID())
    }

    func testRescopingCompletionsForNewBackupOnOriginalDeviceLeavesAllCompletionsUntouched() {
        let sourceHome = UUID()
        let secondHome = UUID()
        let task = sampleTask("Dishes")

        let sourceCompletion = TestFixtures.completion(taskId: task.id, householdId: sourceHome)
        let secondCompletion = TestFixtures.completion(taskId: task.id, householdId: secondHome)

        let backup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [task],
            profile: UserProfile(),
            completions: [sourceCompletion, secondCompletion],
            householdId: sourceHome
        )

        let rescoped = TaskStore.rescopingCompletions(
            from: backup,
            destinationHouseholdId: secondHome,
            knownHouseholdIds: [sourceHome, secondHome]
        )
        let byID = Dictionary(uniqueKeysWithValues: rescoped.map { ($0.id, $0.householdId) })
        XCTAssertEqual(byID[sourceCompletion.id] ?? nil, sourceHome)
        XCTAssertEqual(byID[secondCompletion.id] ?? nil, secondHome)
    }

    func testRescopingCompletionsForLegacyBackupWithoutHouseholdId() {
        let unknownHome = UUID()
        let knownOtherHome = UUID()
        let destHome = UUID()
        let taskInBackup = sampleTask("Laundry")
        let taskNotInBackup = sampleTask("Vacuum")

        let fromUnknownHome = TestFixtures.completion(taskId: taskInBackup.id, householdId: unknownHome)
        let withNilHome = TestFixtures.completion(taskId: taskInBackup.id, householdId: nil)
        let unrelatedFromKnownHome = TestFixtures.completion(taskId: taskNotInBackup.id, householdId: knownOtherHome)
        let unrelatedTask = TestFixtures.completion(taskId: taskNotInBackup.id, householdId: unknownHome)

        let backup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [taskInBackup],
            profile: UserProfile(),
            completions: [fromUnknownHome, withNilHome, unrelatedFromKnownHome, unrelatedTask]
        )

        let rescoped = TaskStore.rescopingCompletions(
            from: backup,
            destinationHouseholdId: destHome,
            knownHouseholdIds: [destHome, knownOtherHome]
        )
        let byID = Dictionary(uniqueKeysWithValues: rescoped.map { ($0.id, $0.householdId) })
        XCTAssertEqual(byID[fromUnknownHome.id] ?? nil, destHome)
        XCTAssertEqual(byID[withNilHome.id] ?? nil, destHome)
        XCTAssertEqual(byID[unrelatedFromKnownHome.id] ?? nil, knownOtherHome)
        XCTAssertEqual(byID[unrelatedTask.id] ?? nil, unknownHome)
    }

    func testReplacingPreviousMemberUpdatesOnlyNonCloudBackedHouseholds() {
        let previous = UserProfile(name: "Fresh Install")
        var restored = UserProfile(name: "Restored Me")
        restored.totalXP = 500
        let housemate = UserProfile(name: "Housemate")

        let localSolo = Household.newLocal(name: "Solo", members: [previous])
        let localWithOther = Household.newLocal(name: "Local Pair", members: [previous, housemate])
        let localAlreadyHasRestored = Household.newLocal(name: "Already Present", members: [previous, restored])
        let localWithoutPrevious = Household.newLocal(name: "Other Local", members: [housemate])
        var sharedOwned = Household.newLocal(name: "Shared Owned", members: [previous, housemate])
        sharedOwned.shareRecordName = "cloudkit.share"
        let sharedJoined = Household.newJoined(
            name: "Shared Joined",
            members: [previous, housemate],
            zoneName: "zone-joined",
            ownerUserRecordName: "_owner"
        )

        let index = HouseholdIndex(
            households: [localSolo, localWithOther, localAlreadyHasRestored, localWithoutPrevious, sharedOwned, sharedJoined],
            activeHouseholdId: localSolo.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        )

        // Same profile ID is a no-op.
        let sameID = DataStore.replacingPreviousMembers(in: index, removing: [previous.id], with: previous)
        XCTAssertEqual(sameID.households[0].members.map(\.id), [previous.id])

        let updated = DataStore.replacingPreviousMembers(in: index, removing: [previous.id], with: restored)
        XCTAssertEqual(updated.households[0].members.map(\.id), [restored.id])
        XCTAssertEqual(updated.households[1].members.map(\.id), [housemate.id, restored.id])
        XCTAssertEqual(updated.households[2].members.map(\.id), [restored.id])
        XCTAssertEqual(updated.households[3].members.map(\.id), [housemate.id])
        XCTAssertEqual(updated.households[4].members.map(\.id), [previous.id, housemate.id])
        XCTAssertEqual(updated.households[5].members.map(\.id), [previous.id, housemate.id])
    }

    @MainActor
    func testExportAndImportIntoFreshDataStorePreservesHistorySuppliesAndSoloMembership() async throws {
        let sourceStore = TaskStore(directory: try temporaryDirectory())
        let source = DataStore.isolated(store: sourceStore)
        await source.load()

        let chore = HouseholdTask(
            id: UUID(), name: "Wash dishes", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .medium,
            supplies: ["Soap"], isActive: true
        )
        await source.addCustomTask(chore)
        await source.completeTask(chore)
        await source.setSupplyStock("Soap", stock: .out)

        let rawExport = await source.exportData()
        let exportedData = try XCTUnwrap(rawExport)
        let decoded = try XCTUnwrap(TaskStore.decodeBackup(exportedData))
        XCTAssertEqual(decoded.version, 1)
        XCTAssertEqual(decoded.householdId, source.activeHouseholdId)
        XCTAssertEqual(decoded.supplyStock, ["Soap": .out])

        // Import into a brand-new DataStore (different household ID and fresh profile ID).
        let destStore = TaskStore(directory: try temporaryDirectory())
        let dest = DataStore.isolated(store: destStore)
        await dest.load()
        XCTAssertNotEqual(dest.activeHouseholdId, source.activeHouseholdId)
        XCTAssertNotEqual(dest.profile.id, source.profile.id)

        try await dest.importData(decoded, into: dest.activeHousehold)

        XCTAssertEqual(dest.activeHouseholdCompletions.count, 1)
        XCTAssertEqual(dest.todayCompletions.count, 1)
        XCTAssertEqual(dest.recentCompletions(for: chore.id).count, 1)
        XCTAssertEqual(dest.householdContributions.count, 1)
        XCTAssertEqual(dest.supplyStock, ["Soap": .out])
        XCTAssertEqual(dest.profile.totalXP, source.profile.totalXP)
        XCTAssertEqual(dest.profile.id, source.profile.id)
        XCTAssertEqual(dest.activeHousehold.members.count, 1)
        XCTAssertEqual(dest.householdProfiles.map(\.id), [source.profile.id])
        XCTAssertFalse(dest.hasMultipleAssignees)
    }

    @MainActor
    func testLegacyBackupWithoutNewKeysStillImportsWithVisibleHistory() async throws {
        let legacyHomeID = UUID()
        let legacyProfile = UserProfile(name: "Old Phone User")
        let chore = sampleTask("Take out trash")
        let completion = TestFixtures.completion(
            taskId: chore.id,
            taskName: chore.name,
            profileId: legacyProfile.id,
            householdId: legacyHomeID
        )

        // Encode without householdId or supplyStock keys (pre-fix v1 format).
        struct LegacyV1Backup: Encodable {
            let version: Int
            let exported: String
            let tasks: [HouseholdTask]
            let profile: UserProfile
            let completions: [TaskCompletion]
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(LegacyV1Backup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [chore],
            profile: legacyProfile,
            completions: [completion]
        ))

        let decoded = try XCTUnwrap(TaskStore.decodeBackup(data))
        XCTAssertNil(decoded.householdId)
        XCTAssertNil(decoded.supplyStock)

        let destStore = TaskStore(directory: try temporaryDirectory())
        let dest = DataStore.isolated(store: destStore)
        await dest.load()
        await dest.setSupplyStock("Existing Soap", stock: .low)

        try await dest.importData(decoded, into: dest.activeHousehold)

        XCTAssertEqual(dest.activeHouseholdCompletions.count, 1)
        XCTAssertEqual(dest.todayCompletions.count, 1)
        XCTAssertEqual(dest.recentCompletions(for: chore.id).count, 1)
        XCTAssertEqual(dest.householdContributions.count, 1)
        XCTAssertEqual(dest.supplyStock, ["Existing Soap": .low])
        XCTAssertEqual(dest.activeHousehold.members.count, 1)
        XCTAssertFalse(dest.hasMultipleAssignees)
    }

    @MainActor
    func testRestoringOnOriginalDevicePreservesOtherHouseholdsCompletions() async throws {
        let store = TaskStore(directory: try temporaryDirectory())
        let app = DataStore.isolated(store: store)
        await app.load()

        let firstHome = app.activeHousehold
        let firstTask = sampleTask("First Home Chore")
        await app.addCustomTask(firstTask)
        await app.completeTask(firstTask)
        let firstCompletion = try XCTUnwrap(app.activeHouseholdCompletions.first)

        await app.createHousehold(name: "Second Home")
        let secondHome = app.activeHousehold
        let secondTask = sampleTask("Second Home Chore")
        await app.addCustomTask(secondTask)
        await app.completeTask(secondTask)
        let secondCompletion = try XCTUnwrap(app.activeHouseholdCompletions.first)

        let rawExport = await app.exportData()
        let exportedData = try XCTUnwrap(rawExport)
        let decoded = try XCTUnwrap(TaskStore.decodeBackup(exportedData))
        try await app.importData(decoded, into: secondHome)

        let reloadedFirst = try XCTUnwrap(app.completions.first { $0.id == firstCompletion.id })
        let reloadedSecond = try XCTUnwrap(app.completions.first { $0.id == secondCompletion.id })
        XCTAssertEqual(reloadedFirst.householdId, firstHome.id)
        XCTAssertEqual(reloadedSecond.householdId, secondHome.id)
        XCTAssertEqual(app.activeHouseholdCompletions.map(\.id), [secondCompletion.id])
    }

    func testRescopingCompletionsForAmbiguousLegacyBackupPreservesOriginalHouseholdIDs() {
        let unknownHomeA = UUID()
        let unknownHomeB = UUID()
        let knownHome = UUID()
        let destHome = UUID()
        let sharedTask = sampleTask("Shared Catalog Task")

        let fromA = TestFixtures.completion(taskId: sharedTask.id, householdId: unknownHomeA)
        let fromB = TestFixtures.completion(taskId: sharedTask.id, householdId: unknownHomeB)
        let withNil = TestFixtures.completion(taskId: sharedTask.id, householdId: nil)

        // Two unknown households sharing a task ID are ambiguous.
        let twoUnknownBackup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [sharedTask],
            profile: UserProfile(),
            completions: [fromA, fromB, withNil]
        )
        let rescopedTwoUnknown = TaskStore.rescopingCompletions(
            from: twoUnknownBackup,
            destinationHouseholdId: destHome,
            knownHouseholdIds: [destHome]
        )
        let twoUnknownByID = Dictionary(uniqueKeysWithValues: rescopedTwoUnknown.map { ($0.id, $0.householdId) })
        XCTAssertEqual(twoUnknownByID[fromA.id] ?? nil, unknownHomeA)
        XCTAssertEqual(twoUnknownByID[fromB.id] ?? nil, unknownHomeB)
        XCTAssertEqual(twoUnknownByID[withNil.id] ?? nil, destHome)

        // A known household and a removed (unknown) household sharing a task ID
        // are also ambiguous and must not reassign the removed household's history.
        let fromKnown = TestFixtures.completion(taskId: sharedTask.id, householdId: knownHome)
        let mixedBackup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [sharedTask],
            profile: UserProfile(),
            completions: [fromKnown, fromA]
        )
        let rescopedMixed = TaskStore.rescopingCompletions(
            from: mixedBackup,
            destinationHouseholdId: destHome,
            knownHouseholdIds: [destHome, knownHome]
        )
        let mixedByID = Dictionary(uniqueKeysWithValues: rescopedMixed.map { ($0.id, $0.householdId) })
        XCTAssertEqual(mixedByID[fromKnown.id] ?? nil, knownHome)
        XCTAssertEqual(mixedByID[fromA.id] ?? nil, unknownHomeA)
    }

    @MainActor
    func testHouseholdIndexWriteFailureThrowsAndRetryAfterRelaunchCleansUpOriginalMember() async throws {
        let root = try temporaryDirectory()
        let store = TaskStore(directory: root)
        let app = DataStore.isolated(store: store)
        await app.load()

        let originalProfileID = app.profile.id
        let destination = app.activeHousehold
        let restoredProfile = UserProfile(name: "Restored User")
        let backup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [],
            profile: restoredProfile,
            completions: [],
            householdId: UUID(),
            supplyStock: [:]
        )

        // Keep households.json readable while injecting a failure at saveHouseholdIndex.
        let attemptsBefore = await store.householdIndexSaveAttempts
        await store.setFailNextHouseholdIndexSave(true)

        do {
            try await app.importData(backup, into: destination)
            XCTFail("Expected index save failure to throw BackupImportError.saveFailed")
        } catch BackupImportError.saveFailed {}

        let attemptsAfter = await store.householdIndexSaveAttempts
        XCTAssertGreaterThan(attemptsAfter, attemptsBefore, "Expected saveHouseholdIndex to be attempted")
        let persistedAfterFailure = await store.loadHouseholdIndex()
        XCTAssertTrue(
            persistedAfterFailure?.activeHousehold?.members.contains { $0.id == originalProfileID } == true,
            "Persisted index should still contain the original member after index save failure"
        )
        let pendingAfterFailure = await store.loadPendingRemovedProfileIDs()
        XCTAssertEqual(pendingAfterFailure, [originalProfileID])

        // Simulate a full app relaunch with a brand-new TaskStore and DataStore,
        // then retry the same backup: the original member must be removed.
        let relaunchedStore = TaskStore(directory: root)
        let relaunched = DataStore.isolated(store: relaunchedStore)
        await relaunched.load()
        XCTAssertEqual(relaunched.profile.id, restoredProfile.id)

        try await relaunched.importData(backup, into: relaunched.activeHousehold)

        XCTAssertEqual(relaunched.activeHousehold.members.map(\.id), [restoredProfile.id])
        XCTAssertFalse(relaunched.activeHousehold.members.contains { $0.id == originalProfileID })
        XCTAssertFalse(relaunched.hasMultipleAssignees)
        let pendingAfterRetry = await relaunchedStore.loadPendingRemovedProfileIDs()
        XCTAssertTrue(pendingAfterRetry.isEmpty)
    }

    @MainActor
    func testPendingRemovalJournalWriteFailureAbortsImportBeforeReplacingProfile() async throws {
        let root = try temporaryDirectory()
        let store = TaskStore(directory: root)
        let app = DataStore.isolated(store: store)
        await app.load()

        let originalProfileID = app.profile.id
        let destination = app.activeHousehold
        let restoredProfile = UserProfile(name: "Restored User")
        let restoredTask = sampleTask("Should Not Be Written")
        let backup = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [restoredTask],
            profile: restoredProfile,
            completions: [],
            householdId: UUID(),
            supplyStock: ["Soap": .out]
        )

        // Block device_state.json so persisting the pending member removal fails.
        let deviceStateURL = root.appendingPathComponent("device_state.json")
        try? FileManager.default.removeItem(at: deviceStateURL)
        try FileManager.default.createDirectory(at: deviceStateURL, withIntermediateDirectories: true)

        do {
            try await app.importData(backup, into: destination)
            XCTFail("Expected pending-removal journal write failure to throw BackupImportError.saveFailed")
        } catch BackupImportError.saveFailed {}

        let persistedProfile = await store.loadProfile()
        let persistedTasks = await store.loadTasks(for: destination.id, mirror: .all)
        XCTAssertEqual(persistedProfile.id, originalProfileID)
        XCTAssertTrue(persistedTasks.isEmpty)
        XCTAssertEqual(app.profile.id, originalProfileID)
        XCTAssertEqual(app.activeHousehold.members.map(\.id), [originalProfileID])
    }

    func testSupplyStockWriteFailureFailsImport() async throws {
        let local = try temporaryDirectory()
        let home = UUID()
        try FileManager.default.createDirectory(
            at: local.appendingPathComponent("households/\(home)/supply_stock.json"),
            withIntermediateDirectories: true
        )
        let content = TaskStore.AppBackup(
            version: 1,
            exported: "2026-02-01T12:00:00Z",
            tasks: [],
            profile: UserProfile(),
            completions: [],
            householdId: home,
            supplyStock: ["Soap": .out]
        )
        do {
            try await TaskStore(directory: local).importBackup(content, householdId: home, mirrors: [home: .all])
            XCTFail("Ignored failure writing supply_stock.json")
        } catch BackupImportError.saveFailed {}
    }
}
