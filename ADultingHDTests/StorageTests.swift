import XCTest
@testable import ADultingHD

final class StorageTests: XCTestCase {
    private func makeStore() throws -> TaskStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return TaskStore(directory: directory)
    }

    func testTaskRoundTrip() async throws {
        let store = try makeStore()
        let householdId = UUID()
        var task = HouseholdTask(
            id: UUID(), name: "Test Task", description: "A test",
            room: "Kitchen", frequency: .weekly, estimatedMinutes: 10,
            difficulty: .easy, supplies: ["Sponge", "Soap"], isActive: true,
            lastCompleted: Date()
        )
        task.isPersonal = true
        task.room = "Galley"
        task.frequency = .unscheduled
        let tasks = [task]

        await store.saveTasks(tasks, for: householdId, mirror: .all)
        let loaded = await store.loadTasks(for: householdId, mirror: .all)

        XCTAssertEqual(loaded.count, tasks.count)
        XCTAssertEqual(loaded.first?.name, "Test Task")
        XCTAssertEqual(loaded.first?.supplies, ["Sponge", "Soap"])
        XCTAssertEqual(loaded.first?.room, "Galley")
        XCTAssertEqual(loaded.first?.frequency, .unscheduled)
        XCTAssertTrue(loaded.first?.isPersonal == true)
    }

    func testPlanningSidecarRestoresOlderWholeFileRewriteAndHonorsLegacyEdits() throws {
        let id = UUID()
        let sourceData = Data("""
        [{"id":"\(id.uuidString)","category":"General","frequency":"Weekly"}]
        """.utf8)
        let sourceFields = try JSONDecoder().decode(
            [TaskStore.StoredTaskPlanningFields].self,
            from: sourceData
        )
        let metadata = [TaskStore.TaskPlanningMetadata(
            id: id,
            room: "Costume Closet",
            scheduleFrequency: .unscheduled,
            legacyCategorySnapshot: "General",
            legacyFrequencySnapshot: "Weekly"
        )]
        let oldRewrite = HouseholdTask(
            id: id, name: "Sort costumes", description: "",
            room: nil, frequency: .weekly, estimatedMinutes: 15,
            difficulty: .medium, supplies: [], isActive: true
        )

        let restored = TaskStore.restoringPlanningMetadata(
            [oldRewrite], sourceFields: sourceFields, metadata: metadata
        )

        XCTAssertEqual(restored.first?.room, "Costume Closet")
        XCTAssertEqual(restored.first?.frequency, .unscheduled)

        let editedSourceData = Data("""
        [{"id":"\(id.uuidString)","category":"Kitchen","frequency":"Monthly"}]
        """.utf8)
        let editedFields = try JSONDecoder().decode(
            [TaskStore.StoredTaskPlanningFields].self,
            from: editedSourceData
        )
        let oldClientEdit = HouseholdTask(
            id: id, name: "Sort costumes", description: "",
            room: "Kitchen", frequency: .monthly, estimatedMinutes: 15,
            difficulty: .medium, supplies: [], isActive: true
        )
        let preservedEdit = TaskStore.restoringPlanningMetadata(
            [oldClientEdit], sourceFields: editedFields, metadata: metadata
        )

        XCTAssertEqual(preservedEdit.first?.room, "Kitchen")
        XCTAssertEqual(preservedEdit.first?.frequency, .monthly)
    }

    func testProfileRoundTrip() async throws {
        let store = try makeStore()
        var profile = UserProfile()
        profile.totalXP = 500
        profile.currentStreak = 7
        profile.longestStreak = 14
        profile.totalTasksCompleted = 42
        profile.unlockedAchievements = ["first_task", "streak_7"]

        await store.saveProfile(profile)
        let loaded = await store.loadProfile()

        XCTAssertEqual(loaded.totalXP, 500)
        XCTAssertEqual(loaded.currentStreak, 7)
        XCTAssertEqual(loaded.longestStreak, 14)
        XCTAssertEqual(loaded.totalTasksCompleted, 42)
        XCTAssertEqual(loaded.unlockedAchievements, ["first_task", "streak_7"])
    }

    func testCompletionsRoundTrip() async throws {
        let store = try makeStore()
        let completions = [
            TaskCompletion(
                id: UUID(), taskId: UUID(), taskName: "Test",
                completedAt: Date(), xpEarned: 20, streakBonus: 4, notes: "Done!"
            )
        ]

        await store.saveCompletions(completions, mirrors: [:])
        let loaded = await store.loadCompletions(mirrors: [:])

        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.taskName, "Test")
        XCTAssertEqual(loaded.first?.xpEarned, 20)
        XCTAssertEqual(loaded.first?.streakBonus, 4)
    }

    func testBackupRoundTrip() async throws {
        let store = try makeStore()
        let householdId = UUID()
        var customTask = HouseholdTask(
            id: UUID(), name: "Sort the costume closet", description: "",
            room: nil, frequency: .unscheduled, estimatedMinutes: 15,
            difficulty: .medium, supplies: [], isActive: true
        )
        customTask.room = "Costume Closet"
        let tasks = taskCatalog.prefix(5).map { $0.toHouseholdTask() } + [customTask]
        var profile = UserProfile()
        profile.totalXP = 250
        profile.totalTasksCompleted = 10

        await store.saveTasks(tasks, for: householdId, mirror: .all)
        await store.saveProfile(profile)

        guard let backupData = await store.exportBackup(householdId: householdId, mirrors: [:]) else {
            XCTFail("Export returned nil")
            return
        }

        // Reset and reimport
        await store.resetAllData()
        let success = await store.importBackup(from: backupData, householdId: householdId, mirrors: [:])

        XCTAssertTrue(success)
        let loadedTasks = await store.loadTasks(for: householdId, mirror: .all)
        let loadedProfile = await store.loadProfile()
        XCTAssertEqual(loadedTasks.count, tasks.count)
        XCTAssertEqual(loadedTasks.last?.room, "Costume Closet")
        XCTAssertEqual(loadedTasks.last?.frequency, .unscheduled)
        XCTAssertEqual(loadedProfile.totalXP, 250)
    }

    func testImportRejectsDuplicateTaskIDs() async throws {
        let store = try makeStore()
        let householdId = UUID()
        let task = HouseholdTask(
            id: UUID(), name: "Duplicate", description: "",
            room: nil, frequency: .unscheduled, estimatedMinutes: 15,
            difficulty: .medium, supplies: [], isActive: true
        )
        let backup = TaskStore.AppBackup(
            version: 1,
            exported: ISO8601DateFormatter().string(from: Date()),
            tasks: [task, task],
            profile: UserProfile(),
            completions: []
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let imported = await store.importBackup(
            from: try encoder.encode(backup),
            householdId: householdId,
            mirrors: [:]
        )

        XCTAssertFalse(imported)

        let completion = TaskCompletion(
            id: UUID(), taskId: task.id, taskName: task.name,
            completedAt: Date(), xpEarned: 10, streakBonus: 0,
            notes: nil, profileId: nil
        )
        let duplicateCompletionBackup = TaskStore.AppBackup(
            version: 1,
            exported: ISO8601DateFormatter().string(from: Date()),
            tasks: [task],
            profile: UserProfile(),
            completions: [completion, completion]
        )

        let importedDuplicateCompletions = await store.importBackup(
            from: try encoder.encode(duplicateCompletionBackup),
            householdId: householdId,
            mirrors: [:]
        )

        XCTAssertFalse(importedDuplicateCompletions)
    }

    func testDecodeBackupReadsContentsWithoutWriting() async throws {
        let store = try makeStore()
        let householdId = UUID()
        let task = HouseholdTask(
            id: UUID(), name: "Existing", description: "",
            room: nil, frequency: .weekly, estimatedMinutes: 15,
            difficulty: .medium, supplies: [], isActive: true
        )
        await store.saveTasks([task], for: householdId, mirror: .all)
        let exportedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let backup = TaskStore.AppBackup(
            version: 1,
            exported: ISO8601DateFormatter().string(from: exportedAt),
            tasks: [],
            profile: UserProfile(),
            completions: [
                TaskCompletion(id: UUID(), taskId: task.id, taskName: "A", completedAt: exportedAt, xpEarned: 10, streakBonus: 0, notes: nil, profileId: nil),
            ]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let decoded = TaskStore.decodeBackup(try encoder.encode(backup))

        XCTAssertEqual(decoded?.tasks.count, 0)
        XCTAssertEqual(decoded?.completions.count, 1)
        XCTAssertEqual(decoded?.exportedAt, exportedAt)
        let tasksAfterDecode = await store.loadTasks(for: householdId, mirror: .all)
        XCTAssertEqual(tasksAfterDecode.map(\.id), [task.id], "Decoding for preview must not change stored data")
        XCTAssertNil(TaskStore.decodeBackup(Data("not json".utf8)))
    }

    func testResetAllDataRemovesAllLocalAndICloudFilesAndResetsState() async throws {
        let localDir = try temporaryDirectory()
        let cloudDir = try temporaryDirectory()
        let store = TaskStore(directory: localDir, cloudDirectory: cloudDir)
        let householdId = UUID()
        let fm = FileManager.default

        // Seed local and iCloud files: current, legacy flat, pre-split,
        // recovery, bootstrap, nested household dirs, and reconciliation marker.
        let localSubdir = localDir.appendingPathComponent("households/\(householdId.uuidString)", isDirectory: true)
        let cloudSubdir = cloudDir.appendingPathComponent("households/\(householdId.uuidString)", isDirectory: true)
        try fm.createDirectory(at: localSubdir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cloudSubdir, withIntermediateDirectories: true)

        let invalidJSON = Data("{not valid json".utf8)
        let sampleData = Data("{}".utf8)
        for name in [
            "tasks.json", "supply_stock.json", "household.json",
            "completions.json", "households.json", "device_state.json",
            "completions.json.pre-split",
            "profile.json.recovery-1234",
            "households.json.bootstrap-5678",
        ] {
            try sampleData.write(to: localDir.appendingPathComponent(name))
        }
        try invalidJSON.write(to: localDir.appendingPathComponent("profile.json"))
        try sampleData.write(to: localSubdir.appendingPathComponent("tasks.json"))

        for name in [
            "tasks.json", "supply_stock.json", "household.json",
            "completions.json", "households.json",
            "tasks.json.recovery-9999",
        ] {
            try sampleData.write(to: cloudDir.appendingPathComponent(name))
        }
        try invalidJSON.write(to: cloudDir.appendingPathComponent("profile.json"))
        try sampleData.write(to: cloudSubdir.appendingPathComponent("tasks.json"))

        // Populate in-memory actor state: unreadableFiles + reconciliationMarkerExists.
        _ = await store.loadProfile()
        await store.beginCloudReconciliation()
        let awaitingBefore = await store.isAwaitingCloudReconciliation
        XCTAssertTrue(awaitingBefore)

        await store.resetAllData()

        let remainingLocal = try fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: nil)
        let remainingCloud = try fm.contentsOfDirectory(at: cloudDir, includingPropertiesForKeys: nil)
        XCTAssertTrue(remainingLocal.isEmpty, "Expected empty local dir, found: \(remainingLocal.map(\.lastPathComponent))")
        XCTAssertTrue(remainingCloud.isEmpty, "Expected empty iCloud dir, found: \(remainingCloud.map(\.lastPathComponent))")
        let awaitingAfter = await store.isAwaitingCloudReconciliation
        XCTAssertFalse(awaitingAfter, "Reconciliation marker state should be cleared on reset")

        // Post-reset save must mirror to iCloud (reconciliation cleared) and
        // must not create a recovery copy (unreadableFiles cleared).
        let saved = await store.saveProfile(UserProfile())
        XCTAssertTrue(saved)
        XCTAssertTrue(fm.fileExists(atPath: cloudDir.appendingPathComponent("profile.json").path))
        let localAfterSave = try fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: nil)
        XCTAssertFalse(localAfterSave.contains { $0.lastPathComponent.contains(".recovery-") })
    }

    @MainActor
    func testCloudKitZoneCacheRemoveAllClearsFilesMemoryAndInvalidatesStaleWrites() async throws {
        let cacheDir = try temporaryDirectory()
        let cache = CloudKitZoneCache(directory: cacheDir)
        let fm = FileManager.default

        // Orphaned cache file for a zone no longer in memory or householdIndex.
        let orphanURL = cacheDir.appendingPathComponent("orphaned-zone.plist")
        try Data("orphan".utf8).write(to: orphanURL)

        var zone = await cache.zone("owner|zone-a")
        zone.token = Data("token-1".utf8)
        await cache.store(zone, for: "owner|zone-a")

        // Capture a copy before removeAll() to simulate an in-flight fetch.
        var inFlight = await cache.zone("owner|zone-a")
        inFlight.token = Data("token-2".utf8)

        await cache.removeAll()

        let remaining = try fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        XCTAssertTrue(remaining.isEmpty, "All persisted zone cache files should be removed")
        let afterRemoval = await cache.zone("owner|zone-a")
        XCTAssertNil(afterRemoval.token)

        // A stale write captured before removeAll() must be ignored.
        await cache.store(inFlight, for: "owner|zone-a")
        let afterStaleWrite = await cache.zone("owner|zone-a")
        XCTAssertNil(afterStaleWrite.token)
        XCTAssertTrue(try fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil).isEmpty)
    }
}
