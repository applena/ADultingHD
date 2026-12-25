import XCTest
@testable import ADultingHD

final class StorageRecoveryTests: XCTestCase {
    private let older = Date(timeIntervalSince1970: 1_700_000_000)
    private let newer = Date(timeIntervalSince1970: 1_700_001_000)

    private func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Unsorted keys can come out in a different order on each call.
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    private func write(_ data: Data, at url: URL, modified: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private func makeTask(name: String = "Sort costumes") -> HouseholdTask {
        HouseholdTask(id: UUID(), name: name, description: "Keep every costume",
                      room: nil, frequency: .unscheduled, estimatedMinutes: 15,
                      difficulty: .medium, supplies: ["Storage boxes"], isActive: true)
    }

    func testDefaultStoresAreIsolatedAndResetDoesNotAffectAnotherInstance() async {
        let first = TaskStore()
        let second = TaskStore()
        var firstProfile = UserProfile()
        firstProfile.name = "First test"
        var secondProfile = UserProfile()
        secondProfile.name = "Second test"
        await first.saveProfile(firstProfile)
        await second.saveProfile(secondProfile)

        let firstLoaded = await first.loadProfile()
        let secondLoaded = await second.loadProfile()
        XCTAssertEqual(firstLoaded.id, firstProfile.id)
        XCTAssertEqual(secondLoaded.id, secondProfile.id)

        await first.resetAllData()
        let secondAfterReset = await second.loadProfile()
        XCTAssertEqual(secondAfterReset.id, secondProfile.id)
        XCTAssertEqual(secondAfterReset.name, "Second test")
    }

    @MainActor
    func testDataStoreInternalStorageIsAlsoIsolatedUnderXCTest() async throws {
        let first = DataStore.isolated()
        let second = DataStore.isolated()
        await first.load()
        await first.addCustomTask(makeTask())
        await second.load()

        XCTAssertEqual(first.tasks.map(\.name), ["Sort costumes"])
        XCTAssertTrue(second.tasks.isEmpty)
        XCTAssertNotEqual(first.profile.id, second.profile.id)
    }

    func testActiveHouseholdIsPerDevice() async throws {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        let phone = TaskStore(directory: root.appendingPathComponent("phone"), cloudDirectory: cloud)
        let mac = TaskStore(directory: root.appendingPathComponent("mac"), cloudDirectory: cloud)
        let home = Household.newLocal(name: "Home", members: [UserProfile()])
        let cabin = Household.newLocal(name: "Cabin", members: [UserProfile()])
        var index = HouseholdIndex(households: [home, cabin], activeHouseholdId: home.id,
                                   schemaVersion: HouseholdIndex.currentSchemaVersion)
        await mac.saveHouseholdIndex(index)

        // The phone first adopts the synced choice, then switches.
        let phoneFirst = await phone.loadHouseholdIndex()
        XCTAssertEqual(phoneFirst?.activeHouseholdId, home.id)
        index.activeHouseholdId = cabin.id
        await phone.saveHouseholdIndex(index)

        // The Mac sees the synced list but keeps its own active household.
        let macIndex = await mac.loadHouseholdIndex()
        XCTAssertEqual(macIndex?.households.count, 2)
        XCTAssertEqual(macIndex?.activeHouseholdId, home.id)
        let phoneIndex = await phone.loadHouseholdIndex()
        XCTAssertEqual(phoneIndex?.activeHouseholdId, cabin.id)

        // If the Mac's household is removed elsewhere, it falls back to the synced one.
        let removed = HouseholdIndex(households: [cabin], activeHouseholdId: cabin.id,
                                     schemaVersion: HouseholdIndex.currentSchemaVersion)
        await phone.saveHouseholdIndex(removed)
        let macAfterRemoval = await mac.loadHouseholdIndex()
        XCTAssertEqual(macAfterRemoval?.activeHouseholdId, cabin.id)
    }

    private func freshPreferences() throws -> UserDefaults {
        let suite = UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    @MainActor
    func testLegacyMigrationWaitsForAnEmptyCloudScanBeforeMirroringDefaults() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let legacy = makeTask()
        try write(encode([legacy]), at: local.appendingPathComponent("tasks.json"), modified: older)
        let files = TaskStore(directory: local, cloudDirectory: cloud)
        let app = DataStore(store: files, defaults: try freshPreferences(), widgetDefaults: nil)
        await app.load()

        XCTAssertEqual(app.tasks.map(\.id), [legacy.id])
        XCTAssertEqual(app.activeHousehold.zoneName, ZoneName.household)
        for name in ["households.json", "profile.json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent(name).path))
        }
        await files.finishCloudReconciliationIfRemoteEmpty()
        try await files.requireReconciledIndexForInvitation()
        for name in ["households.json", "profile.json"] {
            XCTAssertEqual(try Data(contentsOf: cloud.appendingPathComponent(name)),
                           try Data(contentsOf: local.appendingPathComponent(name)))
        }
    }

    @MainActor
    func testStartFreshSkipsRemainingWaitAndBootstrapYieldsToPopulatedHomes() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let placeholder = cloud.appendingPathComponent(".households.json.icloud")
        let indexURL = cloud.appendingPathComponent("households.json")
        try write(Data(), at: placeholder, modified: older)

        let defaults = try freshPreferences()
        var polls = 0
        func launch() async -> DataStore {
            let files = TaskStore(directory: local, cloudDirectory: cloud)
            weak var loadingApp: DataStore?
            let app = DataStore(store: files, defaults: defaults, widgetDefaults: nil, waitForICloudIndexPoll: {
                polls += 1
                guard polls == 1 else {
                    XCTFail("Start fresh should stop the startup wait after the current poll")
                    throw CancellationError()
                }
                let loading = try XCTUnwrap(loadingApp)
                XCTAssertTrue(loading.isWaitingForICloudIndex)
                XCTAssertFalse(loading.isLoaded)
                XCTAssertFalse(FileManager.default.fileExists(atPath: local.appendingPathComponent("households.json").path))
                loading.startFreshLocally()
            })
            loadingApp = app
            await app.load()
            return app
        }

        // Run migration with genuinely empty preferences, then recreate both
        // stores while the placeholder is still the only visible cloud file.
        let first = await launch()
        XCTAssertEqual(polls, 1)
        XCTAssertTrue(first.isLoaded)
        XCTAssertFalse(first.isWaitingForICloudIndex)
        XCTAssertTrue(first.activeHousehold.isOnboardingBootstrap)
        XCTAssertEqual(first.activeHousehold.members.map(\.id), [first.profile.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cloud.path), [placeholder.lastPathComponent])
        let pending = await launch()
        XCTAssertEqual(polls, 1)
        XCTAssertEqual(pending.activeHouseholdId, first.activeHouseholdId)
        await pending.store.finishCloudReconciliationIfRemoteEmpty()
        let saved = await pending.store.saveCompletions([], mirrors: [:])
        XCTAssertTrue(saved)
        let waiting = await pending.store.isAwaitingCloudReconciliation
        XCTAssertTrue(waiting)
        do {
            try await pending.store.saveHouseholdIndexReliably(TestFixtures.householdIndex(named: "Joined"))
            XCTFail("A provisional index must not commit an invitation")
        } catch IncomingHouseholdShareError.awaitingHouseholdIndex { }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cloud.path), [placeholder.lastPathComponent])

        // A second device's older index and files finally download.
        var player = UserProfile()
        player.name = "Alex"
        player.totalXP = 900
        let home = Household.newLocal(name: "Maple House", members: [player])
        let cabin = Household.newLocal(name: "Cabin", members: [player])
        let remote = HouseholdIndex(households: [home, cabin], activeHouseholdId: cabin.id,
                                    schemaVersion: HouseholdIndex.currentSchemaVersion)
        let indexBytes = try encode(remote)
        let homeTask = makeTask(name: "Wash towels")
        let cabinTask = makeTask()
        let done = TestFixtures.completion(taskId: cabinTask.id, taskName: cabinTask.name, at: older,
                                           profileId: player.id, householdId: cabin.id)
        let files = TaskStore(directory: cloud)
        await files.saveTasks([homeTask], for: home.id, mirror: .all)
        await files.saveTasks([cabinTask], for: cabin.id, mirror: .all)
        await files.saveSupplyStock(["Storage boxes": .low], for: cabin.id, mirror: .all)
        try write(encode(player), at: cloud.appendingPathComponent("profile.json"), modified: older)
        try write(encode([done]), at: cloud.appendingPathComponent("completions.json"), modified: older)
        try write(indexBytes, at: indexURL, modified: older)
        try FileManager.default.removeItem(at: placeholder)

        // A save can race ahead of the reload that discovers the download.
        await pending.store.saveHouseholdIndex(pending.householdIndex)
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)

        await pending.load()
        let relaunched = await launch()
        for recovered in [pending, relaunched] {
            XCTAssertEqual(recovered.householdIndex.households.map(\.id), [home.id, cabin.id])
            XCTAssertEqual(recovered.activeHouseholdId, cabin.id)
            XCTAssertEqual(recovered.tasks.map(\.id), [cabinTask.id])
            XCTAssertEqual(recovered.supplyStock, ["Storage boxes": .low])
            XCTAssertEqual(recovered.profile.id, player.id)
            XCTAssertEqual(recovered.profile.totalXP, 900)
            XCTAssertEqual(recovered.completions.map(\.id), [done.id])
        }
        XCTAssertEqual(polls, 1)
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
        let reopened = TaskStore(directory: local, cloudDirectory: cloud)
        let stillWaiting = await reopened.isAwaitingCloudReconciliation
        XCTAssertFalse(stillWaiting)
        let otherTasks = await reopened.loadTasks(for: home.id, mirror: .all)
        XCTAssertEqual(otherTasks.map(\.id), [homeTask.id])
    }

    @MainActor
    func testPendingICloudIndexLoadsAutomaticallyWhenDownloadFinishes() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let placeholder = cloud.appendingPathComponent(".households.json.icloud")
        let remoteIndexURL = cloud.appendingPathComponent("households.json")
        let remoteProfileURL = cloud.appendingPathComponent("profile.json")
        try write(Data(), at: placeholder, modified: older)

        var player = UserProfile()
        player.name = "Alex"
        let home = Household.newLocal(name: "Maple House", members: [player])
        let index = HouseholdIndex(households: [home], activeHouseholdId: home.id,
                                   schemaVersion: HouseholdIndex.currentSchemaVersion)
        let indexBytes = try encode(index)
        let profileBytes = try encode(player)
        let task = makeTask()
        let remoteFiles = TaskStore(directory: cloud)
        weak var loadingApp: DataStore?
        var polls = 0
        let app = DataStore(
            store: TaskStore(directory: local, cloudDirectory: cloud),
            defaults: try freshPreferences(), widgetDefaults: nil, waitForICloudIndexPoll: { [self] in
                polls += 1
                guard polls <= 2 else {
                    XCTFail("Startup should finish after the downloaded index is available")
                    throw CancellationError()
                }
                let loading = try XCTUnwrap(loadingApp)
                XCTAssertTrue(loading.isWaitingForICloudIndex)
                XCTAssertFalse(loading.isLoaded)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cloud.path), [placeholder.lastPathComponent])
                guard polls == 2 else { return }
                await remoteFiles.saveTasks([task], for: home.id, mirror: .all)
                try write(profileBytes, at: remoteProfileURL, modified: older)
                try write(indexBytes, at: remoteIndexURL, modified: older)
                try FileManager.default.removeItem(at: placeholder)
            }
        )
        loadingApp = app
        await app.load()

        XCTAssertEqual(polls, 2)
        XCTAssertTrue(app.isLoaded)
        XCTAssertFalse(app.isWaitingForICloudIndex)
        XCTAssertEqual(app.activeHouseholdId, home.id)
        XCTAssertEqual(app.profile.id, player.id)
        XCTAssertEqual(app.tasks.map(\.id), [task.id])
        XCTAssertEqual(try Data(contentsOf: remoteIndexURL), indexBytes)
        XCTAssertEqual(try Data(contentsOf: remoteProfileURL), profileBytes)
        let waiting = await app.store.isAwaitingCloudReconciliation
        XCTAssertFalse(waiting)
    }

    func testUndownloadedCloudIndexIsDetectedAndBootstrapIsNotMirrored() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        // iCloud has the user's index, but only as a placeholder so far.
        try Data().write(to: cloud.appendingPathComponent(".households.json.icloud"))
        let store = TaskStore(directory: local, cloudDirectory: cloud)

        let pending = await store.cloudMayHoldUndownloadedIndex()
        XCTAssertTrue(pending)
        await store.saveBootstrapHouseholdIndex(TestFixtures.householdIndex(named: "Bootstrap"))
        await store.saveProfile(UserProfile())

        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("households.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("profile.json").path))
        // Gathering finished, but iCloud still lists an index: keep waiting.
        await store.finishCloudReconciliationIfRemoteEmpty()
        let stillWaiting = await store.isAwaitingCloudReconciliation
        XCTAssertTrue(stillWaiting)
    }

    func testRemoteIndexWinsOverNewerUnmirroredBootstrap() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let remote = TestFixtures.householdIndex(named: "Maple House")
        var remoteProfile = UserProfile()
        remoteProfile.totalXP = 900
        try write(try encode(remote), at: cloud.appendingPathComponent("households.json"), modified: older)
        try write(try encode(remoteProfile), at: cloud.appendingPathComponent("profile.json"), modified: older)

        await store.saveBootstrapHouseholdIndex(TestFixtures.householdIndex(named: "Bootstrap"))
        await store.saveProfile(UserProfile()) // newer than the remote copy

        let loaded = await store.loadHouseholdIndex()
        XCTAssertEqual(loaded?.households.map(\.name), ["Maple House"])
        let profile = await store.loadProfile()
        XCTAssertEqual(profile.totalXP, 900, "The synced profile must load instead of the bootstrap one")
        let waiting = await store.isAwaitingCloudReconciliation
        XCTAssertFalse(waiting)
    }

    func testBootstrapIsMirroredOnceICloudHoldsNoIndex() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let store = TaskStore(directory: local, cloudDirectory: cloud)

        let pending = await store.cloudMayHoldUndownloadedIndex()
        XCTAssertFalse(pending)
        await store.saveBootstrapHouseholdIndex(TestFixtures.householdIndex(named: "New Home"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("households.json").path))

        await store.finishCloudReconciliationIfRemoteEmpty()

        XCTAssertTrue(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("households.json").path))
        let waiting = await store.isAwaitingCloudReconciliation
        XCTAssertFalse(waiting)
    }

    func testEveryWorkspaceFileFallsBackToOlderValidLocalCopyWithoutRewritingIt() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let task = makeTask()
        var profile = UserProfile()
        profile.name = "Alex"
        let household = Household.newLocal(name: "Maple House", members: [profile])
        let index = HouseholdIndex(households: [household], activeHouseholdId: household.id,
                                   schemaVersion: HouseholdIndex.currentSchemaVersion)
        let completion = TaskCompletion(id: UUID(), taskId: task.id, taskName: task.name,
                                        completedAt: older, xpEarned: 20, streakBonus: 0, notes: nil,
                                        profileId: profile.id)
        let workspace = "households/\(household.id.uuidString)/"
        let files = [
            ("profile.json", try encode(profile)),
            ("completions.json", try encode([completion])),
            ("households.json", try encode(index)),
            (workspace + "tasks.json", try encode([task])),
            (workspace + "supply_stock.json", try encode(["Storage boxes": SupplyStock.low]))
        ]
        let corrupt = Data("{unfinished".utf8)
        for (name, data) in files {
            try write(data, at: local.appendingPathComponent(name), modified: older)
            try write(corrupt, at: cloud.appendingPathComponent(name), modified: newer)
        }

        let loadedTasks = await store.loadTasks(for: household.id, mirror: .all)
        let loadedProfile = await store.loadProfile()
        let loadedCompletions = await store.loadCompletions(mirrors: [:])
        let loadedIndex = await store.loadHouseholdIndex()
        let loadedStock = await store.loadSupplyStock(for: household.id, mirror: .all)
        XCTAssertEqual(loadedTasks.map(\.id), [task.id])
        XCTAssertEqual(loadedProfile.id, profile.id)
        XCTAssertEqual(loadedCompletions.map(\.id), [completion.id])
        XCTAssertEqual(loadedIndex?.activeHouseholdId, household.id)
        XCTAssertEqual(loadedStock, ["Storage boxes": .low])
        for (name, data) in files {
            XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent(name)), data)
            XCTAssertEqual(try Data(contentsOf: cloud.appendingPathComponent(name)), corrupt)
        }
    }

    func testProfileChoosesNewestValidCopyAndFallsBackFromCorruptLocalCopy() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        var localProfile = UserProfile()
        localProfile.name = "Old name"
        var cloudProfile = localProfile
        cloudProfile.name = "New name"
        let localURL = local.appendingPathComponent("profile.json")
        let cloudURL = cloud.appendingPathComponent("profile.json")
        let cloudData = try encode(cloudProfile)
        try write(encode(localProfile), at: localURL, modified: older)
        try write(cloudData, at: cloudURL, modified: newer)
        let newest = await store.loadProfile()
        XCTAssertEqual(newest.name, "New name")

        try write(Data("broken".utf8), at: localURL, modified: newer.addingTimeInterval(100))
        let recovered = await store.loadProfile()
        XCTAssertEqual(recovered.id, cloudProfile.id)
        XCTAssertEqual(recovered.name, "New name")
        XCTAssertEqual(try Data(contentsOf: cloudURL), cloudData)
    }

    /// #110 step 4: only a real change may replace the profile another
    /// device wrote. Before, any save (switching households, joining)
    /// re-mirrored this device's stale copy over it.
    func testAnUnchangedSaveKeepsANewerProfileFromAnotherDevice() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        var mine = UserProfile()
        mine.name = "Adam"
        mine.totalXP = 100
        await store.saveProfile(mine)
        try FileManager.default.setAttributes([.modificationDate: older],
                                              ofItemAtPath: local.appendingPathComponent("profile.json").path)
        var theirs = mine
        theirs.totalXP = 140
        let cloudURL = cloud.appendingPathComponent("profile.json")
        let theirData = try encode(theirs)
        try write(theirData, at: cloudURL, modified: newer)

        await store.saveProfile(mine)
        XCTAssertEqual(try Data(contentsOf: cloudURL), theirData, "The newer iCloud copy is left untouched")

        mine.totalXP = 120
        await store.saveProfile(mine)
        let loaded = await store.loadProfile()
        XCTAssertEqual(loaded.totalXP, 120, "A real change still syncs")
    }

    func testPlanningSidecarFallsBackToValidCopyForLegacyTasks() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let id = UUID()
        var task = makeTask()
        task.room = "Costume Closet"
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encode(task)) as? [String: Any])
        object.removeValue(forKey: "room")
        object.removeValue(forKey: "scheduleFrequency")
        object["category"] = "General"
        object["frequency"] = "Weekly"
        let taskData = try JSONSerialization.data(withJSONObject: [object])
        let prefix = "households/\(id.uuidString)/"
        let metadata = [TaskStore.TaskPlanningMetadata(id: task.id, room: "Costume Closet",
                                                       scheduleFrequency: .unscheduled,
                                                       legacyCategorySnapshot: "General",
                                                       legacyFrequencySnapshot: "Weekly")]
        try write(taskData, at: local.appendingPathComponent(prefix + "tasks.json"), modified: older)
        try write(encode(metadata), at: local.appendingPathComponent(prefix + "task_planning.json"), modified: older)
        try write(Data("broken".utf8), at: cloud.appendingPathComponent(prefix + "task_planning.json"), modified: newer)

        let recovered = await store.loadTasks(for: id, mirror: .all)
        XCTAssertEqual(recovered.first?.room, "Costume Closet")
        XCTAssertEqual(recovered.first?.frequency, .unscheduled)
    }

    func testUnreadableProfileCopiesArePreservedDuringLoadAndBeforeExplicitReplacement() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let localCorrupt = Data("local recovery bytes".utf8)
        let cloudCorrupt = Data("cloud recovery bytes".utf8)
        try write(localCorrupt, at: local.appendingPathComponent("profile.json"), modified: older)
        try write(cloudCorrupt, at: cloud.appendingPathComponent("profile.json"), modified: newer)

        _ = await store.loadProfile()
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent("profile.json")), localCorrupt)
        XCTAssertEqual(try Data(contentsOf: cloud.appendingPathComponent("profile.json")), cloudCorrupt)

        var replacement = UserProfile()
        replacement.name = "Recovered player"
        await store.saveProfile(replacement)
        for (directory, expected) in [(local, localCorrupt), (cloud, cloudCorrupt)] {
            let copies = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("profile.json.recovery-") }
            XCTAssertEqual(copies.count, 1)
            let copy = try XCTUnwrap(copies.first)
            XCTAssertEqual(try Data(contentsOf: copy), expected)
        }
        let loaded = await store.loadProfile()
        XCTAssertEqual(loaded.id, replacement.id)
    }

    func testReliableWorkspaceSavePersistsTasksPlanningAndStockWhenCloudWriteFails() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let blockedCloud = root.appendingPathComponent("cloud-is-a-file")
        try Data("not a directory".utf8).write(to: blockedCloud)
        let store = TaskStore(directory: local, cloudDirectory: blockedCloud)
        let id = UUID()
        var task = makeTask()
        task.room = "Costume Closet"
        try await store.saveWorkspaceReliably(tasks: [task], supplyStock: ["Storage boxes": .out], for: id, mirror: .all)

        let reopened = TaskStore(directory: local)
        let loaded = await reopened.loadTasks(for: id, mirror: .all)
        let stock = await reopened.loadSupplyStock(for: id, mirror: .all)
        XCTAssertEqual(loaded.map(\.id), [task.id])
        XCTAssertEqual(loaded.first?.room, "Costume Closet")
        XCTAssertEqual(stock, ["Storage boxes": .out])
        let metadataURL = local.appendingPathComponent("households/\(id.uuidString)/task_planning.json")
        let metadata = try JSONDecoder().decode([TaskStore.TaskPlanningMetadata].self, from: Data(contentsOf: metadataURL))
        XCTAssertEqual(metadata.first?.scheduleFrequency, .unscheduled)
        XCTAssertEqual(try Data(contentsOf: blockedCloud), Data("not a directory".utf8))
    }

    func testReliableWorkspaceSaveThrowsBeforeCloudWriteWhenLocalDirectoryIsBlocked() async throws {
        let root = try temporaryDirectory()
        let blockedLocal = root.appendingPathComponent("local-is-a-file")
        let cloud = root.appendingPathComponent("cloud")
        let sentinel = Data("preserve me".utf8)
        try sentinel.write(to: blockedLocal)
        let store = TaskStore(directory: blockedLocal, cloudDirectory: cloud)
        do {
            try await store.saveWorkspaceReliably(tasks: [makeTask()], supplyStock: [:], for: UUID(), mirror: .all)
            XCTFail("A failed local write must not report a saved household")
        } catch {
            XCTAssertTrue(error is CocoaError)
        }
        XCTAssertEqual(try Data(contentsOf: blockedLocal), sentinel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.path))
    }

    func testDuplicateTaskIDsInNewestCopyFallBackToValidCopy() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let id = UUID()
        let task = makeTask()
        let path = "households/\(id.uuidString)/tasks.json"
        try write(encode([task]), at: local.appendingPathComponent(path), modified: older)
        try write(encode([task, task]), at: cloud.appendingPathComponent(path), modified: newer)

        let loaded = await store.loadTasks(for: id, mirror: .all)
        XCTAssertEqual(loaded.map(\.id), [task.id])
    }

    func testUnchangedSaveDoesNotRewriteLocalOrCloudCopies() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let index = TestFixtures.householdIndex(named: "Home")
        await store.saveHouseholdIndex(index)

        let files = [local, cloud].map { $0.appendingPathComponent("households.json") }
        let past = Date(timeIntervalSince1970: 1_000_000)
        for file in files {
            try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)
        }
        await store.saveHouseholdIndex(index)

        for file in files {
            let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
            XCTAssertEqual(modified, past, file.path)
        }
    }
}
