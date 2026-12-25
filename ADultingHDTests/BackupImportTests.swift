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
}
