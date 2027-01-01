import XCTest
@testable import ADultingHD

/// #273: a device must never write over an iCloud copy it hasn't read, and
/// what was done here meanwhile joins that copy once it arrives.
@MainActor
final class UnreadCloudFilesTests: XCTestCase {
    /// An iCloud folder written by the user's Mac: an open home with two
    /// chores and a supply level, a second home "Cabin", and 900 XP. The
    /// phone is new: its folder is empty.
    private struct Fixture {
        let root: URL
        let player: UserProfile
        let home: UUID
        let cabin: UUID
        var cloud: URL { root.appendingPathComponent("cloud") }
        var phone: URL { root.appendingPathComponent("phone") }

        func path(_ name: String, in home: UUID) -> String { "households/\(home.uuidString)/\(name)" }
        func file(_ path: String) -> URL { cloud.appendingPathComponent(path) }
        func placeholder(_ path: String) -> URL {
            let url = file(path)
            return url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        }

        /// Every file but the index.
        var contents: [String] {
            ["profile.json", "completions.json"] + [home, cabin].flatMap { home in
                ["tasks.json", "task_planning.json", "supply_stock.json", "private_tasks.json",
                 "private_task_planning.json", "private_supply_stock.json"].map { path($0, in: home) }
            }
        }

        /// Puts `paths` back to not downloaded, as a new device first sees them.
        func evict(_ paths: [String]) throws {
            for path in paths where FileManager.default.fileExists(atPath: file(path).path) {
                try FileManager.default.moveItem(at: file(path), to: placeholder(path))
            }
        }

        func download(_ paths: [String]) throws {
            for path in paths where FileManager.default.fileExists(atPath: placeholder(path).path) {
                try? FileManager.default.removeItem(at: file(path))
                try FileManager.default.moveItem(at: placeholder(path), to: file(path))
            }
        }

        func setReadable(_ readable: Bool, _ paths: [String]) throws {
            for path in paths where FileManager.default.fileExists(atPath: file(path).path) {
                try FileManager.default.setAttributes([.posixPermissions: readable ? 0o644 : 0], ofItemAtPath: file(path).path)
            }
        }

        /// The files' bytes, wherever they are, to prove nothing was written.
        func bytes(_ paths: [String]) throws -> [String: Data] {
            var bytes: [String: Data] = [:]
            for path in paths {
                for url in [file(path), placeholder(path)] where FileManager.default.fileExists(atPath: url.path) {
                    bytes[url.path] = try Data(contentsOf: url)
                }
            }
            return bytes
        }
    }

    private func chore(_ name: String, personal: Bool = false) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: nil, frequency: .daily,
            estimatedMinutes: 10, difficulty: .easy, supplies: ["Soap"], isActive: true
        )
        task.isPersonal = personal
        return task
    }

    private func fixture(shared: Bool = false) async throws -> Fixture {
        var player = UserProfile(name: "Alex")
        player.totalXP = 900
        var home = Household.newLocal(name: "Maple House", members: [player])
        if shared { home.shareRecordName = "share" }
        let cabin = Household.newLocal(name: "Cabin", members: [player])
        let fixture = Fixture(root: try temporaryDirectory(), player: player, home: home.id, cabin: cabin.id)
        let mac = TaskStore(directory: fixture.root.appendingPathComponent("mac"), cloudDirectory: fixture.cloud)
        await mac.saveHouseholdIndex(HouseholdIndex(
            households: [home, cabin], activeHouseholdId: home.id, schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        await mac.saveProfile(player)
        let tasks = [chore("Dishes", personal: shared), chore("Laundry", personal: shared)]
        await mac.saveTasks(tasks, for: home.id, mirror: home.taskMirror)
        await mac.saveSupplyStock(["Soap": .low], for: home.id, mirror: home.taskMirror)
        await mac.saveTasks([chore("Chop wood")], for: cabin.id, mirror: .all)
        await mac.saveSupplyStock(["Soap": .out], for: cabin.id, mirror: .all)
        return fixture
    }

    private func launch(
        _ fixture: Fixture, folder: URL? = nil, defaults: UserDefaults? = nil,
        poll: @escaping @MainActor () async throws -> Void = { throw CancellationError() }
    ) async throws -> DataStore {
        let app = DataStore(
            store: TaskStore(directory: folder ?? fixture.phone, cloudDirectory: fixture.cloud),
            defaults: try defaults ?? freshPreferences(), widgetDefaults: nil, ckSync: .makeOfflineFixture(),
            waitForICloudIndexPoll: poll
        )
        await app.load()
        return app
    }

    private func names(_ app: DataStore) -> [String] { app.tasks.map(\.name).sorted() }

    /// What the phone shows now, and what another new device would load.
    private func assertOriginals(
        _ fixture: Fixture, on phone: DataStore, chores: [String], file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        await phone.load()
        let other = try await launch(fixture, folder: fixture.root.appendingPathComponent(UUID().uuidString))
        for app in [phone, other] {
            if app.activeHouseholdId != fixture.home { await app.switchHousehold(to: fixture.home) }
            XCTAssertEqual(names(app), chores.sorted(), file: file, line: line)
            XCTAssertEqual(app.supplyStock["Soap"], .low, file: file, line: line)
            XCTAssertEqual(app.profile.id, fixture.player.id, file: file, line: line)
            XCTAssertEqual(app.profile.totalXP, 900, file: file, line: line)
            for home in app.listHouseholds() {
                XCTAssertEqual(home.members.map(\.id), [fixture.player.id], home.name, file: file, line: line)
            }
        }
    }

    // MARK: - The five cases in #273

    func testLaunchingBeforeTheFilesDownloadWritesNothing() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let before = try fixture.bytes(fixture.contents + ["households.json"])

        let phone = try await launch(fixture)

        XCTAssertEqual(try fixture.bytes(fixture.contents + ["households.json"]), before)
        XCTAssertEqual(phone.activeHousehold.members.map(\.id), [fixture.player.id])
        try fixture.download(fixture.contents)
        try await assertOriginals(fixture, on: phone, chores: ["Dishes", "Laundry"])
    }

    func testAStarterChorePickedBeforeTheFilesDownloadJoinsThem() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let phone = try await launch(fixture)
        let before = try fixture.bytes(fixture.contents)

        await phone.seedOnboardingTasks(recommendedTasks: [], customTasks: [chore("Starter")])
        await phone.setSupplyStock("Soap", stock: .inStock)
        await phone.setSupplyStock("Sponges", stock: .out)

        XCTAssertEqual(try fixture.bytes(fixture.contents), before)
        XCTAssertEqual(names(phone), ["Starter"])
        try fixture.download(fixture.contents)
        try await assertOriginals(fixture, on: phone, chores: ["Dishes", "Laundry", "Starter"])
        XCTAssertEqual(phone.supplyStock["Sponges"], .out)
    }

    func testATemporaryHomeGivesWayToFilesThatArriveAfterTheIndex() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents + ["households.json"])
        let phone = try await launch(fixture)
        XCTAssertTrue(phone.activeHousehold.isOnboardingBootstrap)
        await phone.renameActiveProfile(to: "Sam")

        try fixture.download(["households.json"])
        await phone.load()
        XCTAssertEqual(phone.activeHouseholdId, fixture.home)
        XCTAssertEqual(phone.activeHousehold.members.map(\.id), [fixture.player.id])

        try fixture.download(fixture.contents)
        try await assertOriginals(fixture, on: phone, chores: ["Dishes", "Laundry"])
    }

    func testChoresAddedWhileTheFilesCannotBeReadJoinThem() async throws {
        let fixture = try await fixture()
        try fixture.setReadable(false, fixture.contents)
        let offline = try await launch(fixture)
        await offline.addCustomTask(chore("Offline"))

        try fixture.setReadable(true, fixture.contents)
        let online = try await launch(fixture)
        await online.addCustomTask(chore("Online"))

        try await assertOriginals(fixture, on: online, chores: ["Dishes", "Laundry", "Offline", "Online"])
    }

    func testVisitingAHomeThatHasNotDownloadedWritesNothingToIt() async throws {
        let fixture = try await fixture()
        let phone = try await launch(fixture)
        let files = fixture.contents.filter { $0.contains(fixture.cabin.uuidString) }
        try fixture.evict(files)
        let before = try fixture.bytes(files)

        await phone.switchHousehold(to: fixture.cabin)
        await phone.switchHousehold(to: fixture.home)

        XCTAssertEqual(try fixture.bytes(files), before)
        try fixture.download(files)
        await phone.switchHousehold(to: fixture.cabin)
        XCTAssertEqual(names(phone), ["Chop wood"])
        XCTAssertEqual(phone.supplyStock["Soap"], .out)
        await phone.switchHousehold(to: fixture.home)
        try await assertOriginals(fixture, on: phone, chores: ["Dishes", "Laundry"])
    }

    // MARK: - While files are on their way

    func testFilesThatArriveDuringTheStartupWaitLoadAtOnce() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        var polls = 0
        let phone = try await launch(fixture) {
            polls += 1
            if polls == 1 { try fixture.download(["profile.json"]) }
            if polls == 2 { try fixture.download(fixture.contents) }
            if polls > 2 { throw CancellationError() }
        }

        XCTAssertEqual(polls, 2)
        XCTAssertFalse(phone.isWaitingForICloudIndex)
        XCTAssertEqual(names(phone), ["Dishes", "Laundry"])
        XCTAssertEqual(phone.profile.id, fixture.player.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.phone.appendingPathComponent(".cloud-pending").path))
    }

    func testStartFreshEndsTheWaitForFiles() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let before = try fixture.bytes(fixture.contents)
        weak var loading: DataStore?
        var polls = 0
        let phone = DataStore(
            store: TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud), defaults: try freshPreferences(),
            widgetDefaults: nil, ckSync: .makeOfflineFixture(),
            waitForICloudIndexPoll: {
                polls += 1
                XCTAssertEqual(loading?.isWaitingForICloudIndex, true)
                loading?.startFreshLocally()
            }
        )
        loading = phone
        await phone.load()

        XCTAssertEqual(polls, 1)
        XCTAssertTrue(phone.isLoaded)
        XCTAssertTrue(phone.tasks.isEmpty)
        XCTAssertEqual(try fixture.bytes(fixture.contents), before)
        try fixture.download(fixture.contents)
        try await assertOriginals(fixture, on: phone, chores: ["Dishes", "Laundry"])
    }

    func testAnEmptyContainerAddsNoWait() async throws {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let phone = DataStore(
            store: TaskStore(directory: root.appendingPathComponent("phone"), cloudDirectory: cloud),
            defaults: try freshPreferences(), widgetDefaults: nil, ckSync: .makeOfflineFixture(),
            waitForICloudIndexPoll: { XCTFail("Nothing to wait for") }
        )
        await phone.load()
        XCTAssertFalse(phone.missingCloudData.any)
        XCTAssertEqual(phone.activeHousehold.members.map(\.id), [phone.profile.id])
    }

    func testWithoutICloudNothingIsHeldBack() async throws {
        let local = try temporaryDirectory()
        let phone = DataStore(
            store: TaskStore(directory: local), defaults: try freshPreferences(), widgetDefaults: nil,
            ckSync: .makeOfflineFixture(), waitForICloudIndexPoll: { XCTFail("Nothing to wait for") }
        )
        await phone.load()
        await phone.addCustomTask(chore("Dishes"))
        await phone.load()
        XCTAssertEqual(names(phone), ["Dishes"])
        XCTAssertFalse(phone.missingCloudData.any)
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.appendingPathComponent(".cloud-pending").path))
    }

    func testARelaunchKeepsWhatWasDoneWhileWaiting() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let first = try await launch(fixture)
        await first.addCustomTask(chore("Sweep"))
        await first.addCustomTask(chore("Mop", personal: true))
        await first.addCustomTask(chore("Changed my mind"))
        await first.deleteTask(try XCTUnwrap(first.tasks.first { $0.name == "Changed my mind" }))
        let standIn = first.profile.id
        XCTAssertNotEqual(standIn, fixture.player.id)

        let second = try await launch(fixture)
        XCTAssertEqual(second.profile.id, standIn, "One stand-in, not one per launch")
        XCTAssertEqual(names(second), ["Mop", "Sweep"])
        await second.load()

        try fixture.download(fixture.contents)
        let third = try await launch(fixture)
        try await assertOriginals(fixture, on: third, chores: ["Dishes", "Laundry", "Mop", "Sweep"])
        // The stand-in's chores are the user's.
        XCTAssertEqual(third.tasks.filter { $0.createdBy != nil }.map(\.createdBy), [fixture.player.id, fixture.player.id])
        XCTAssertEqual(third.tasks.first { $0.name == "Mop" }?.defaultAssigneeId, fixture.player.id)
        let other = try await launch(fixture, folder: fixture.root.appendingPathComponent("other"))
        XCTAssertEqual(other.tasks.first { $0.name == "Mop" }?.defaultAssigneeId, fixture.player.id)
        // Settled for good: a chore deleted now stays deleted.
        await third.deleteTask(try XCTUnwrap(third.tasks.first { $0.name == "Dishes" }))
        try await assertOriginals(fixture, on: third, chores: ["Laundry", "Mop", "Sweep"])
    }

    /// A device that had the files can lose its copy to iCloud's eviction.
    func testEditsMadeWhileAKnownFileIsEvictedJoinTheOtherDevices() async throws {
        let fixture = try await fixture()
        let phone = try await launch(fixture)
        let mac = try await launch(fixture, folder: fixture.root.appendingPathComponent("mac"))
        let files = [fixture.path("tasks.json", in: fixture.home), fixture.path("task_planning.json", in: fixture.home)]
        for name in ["Windows", "Gutters"] { await mac.addCustomTask(chore(name)) }
        await phone.load()
        XCTAssertEqual(names(phone), ["Dishes", "Gutters", "Laundry", "Windows"])

        // The Mac's next changes are in iCloud, but not on the phone.
        await mac.deleteTask(try XCTUnwrap(mac.tasks.first { $0.name == "Gutters" }))
        await mac.addCustomTask(chore("New on Mac"))
        var dishes = try XCTUnwrap(mac.tasks.first { $0.name == "Dishes" })
        dishes.estimatedMinutes = 45
        await mac.updateTask(dishes)
        try fixture.evict(files)
        dishes = try XCTUnwrap(phone.tasks.first { $0.name == "Dishes" })
        dishes.description = "By hand"
        await phone.updateTask(dishes)
        await phone.deleteTask(try XCTUnwrap(phone.tasks.first { $0.name == "Windows" }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file(files[0]).path))
        XCTAssertFalse(phone.missingCloudData.any, "The phone knows this user and home")

        try fixture.download(files)
        try await assertOriginals(fixture, on: phone, chores: ["Dishes", "Laundry", "New on Mac"])
        dishes = try XCTUnwrap(phone.tasks.first { $0.name == "Dishes" })
        XCTAssertEqual(dishes.description, "By hand")
        XCTAssertEqual(dishes.estimatedMinutes, 45)
    }

    func testAnEvictedIndexKeepsBothDevicesHomes() async throws {
        let fixture = try await fixture()
        let phone = try await launch(fixture)
        await phone.renameHousehold(fixture.cabin, to: "Lake cabin")
        let mac = try await launch(fixture, folder: fixture.root.appendingPathComponent("mac"))
        await mac.createHousehold(name: "Boat")
        try fixture.evict(["households.json"])
        let before = try fixture.bytes(["households.json"])

        await phone.renameHousehold(fixture.home, to: "Flat")
        await phone.createHousehold(name: "Shed")
        XCTAssertEqual(try fixture.bytes(["households.json"]), before)

        try fixture.download(["households.json"])
        await phone.load()
        await mac.load()
        for app in [phone, mac] {
            XCTAssertEqual(app.listHouseholds().map(\.name).sorted(), ["Boat", "Flat", "Lake cabin", "Shed"])
        }
        XCTAssertEqual(phone.activeHousehold.name, "Shed")
    }

    /// The Mac shares a home while the phone, without the index, renames it.
    func testAnEvictedIndexKeepsAShareMadeElsewhere() async throws {
        let fixture = try await fixture()
        let phone = try await launch(fixture)
        let mac = try await launch(fixture, folder: fixture.root.appendingPathComponent("mac"))
        mac.editHouseholdIndex { $0.households[1].shareRecordName = "share" }
        await mac.saveSharingChangeWhileSerialized(of: fixture.cabin)
        try fixture.evict(["households.json"])
        await phone.renameHousehold(fixture.cabin, to: "Lake cabin")

        try fixture.download(["households.json"])
        await phone.load()
        let cabin = try XCTUnwrap(phone.listHouseholds().first { $0.id == fixture.cabin })
        XCTAssertEqual(cabin.name, "Lake cabin")
        XCTAssertEqual(cabin.shareRecordName, "share")
    }

    func testHomesRemovedOnBothSidesStayRemoved() throws {
        let home = Household.newLocal(name: "Home", members: []), cabin = Household.newLocal(name: "Cabin", members: [])
        let both = HouseholdIndex(households: [home, cabin], activeHouseholdId: home.id,
                                  schemaVersion: HouseholdIndex.currentSchemaVersion)
        var mine = both, cloud = both
        mine.removeHousehold(cabin.id)
        cloud.removeHousehold(home.id)
        cloud.activeHouseholdId = cabin.id

        let merged = UnreadCloudMerge.index(base: .init(value: both, wasSynced: true), mine: mine, cloud: cloud)

        XCTAssertEqual(merged.householdIDsToErase, [home.id, cabin.id])
        XCTAssertEqual(merged.households.count, 1)
        XCTAssertFalse(merged.householdIDsToErase.contains(merged.households[0].id))
        XCTAssertEqual(merged.activeHouseholdId, merged.households[0].id)
    }

    /// Listed only after the load that looked for it, and not reloaded since.
    func testAFileListedAfterTheLoadIsNotWrittenOver() async throws {
        let fixture = try await fixture()
        let tasks = fixture.path("tasks.json", in: fixture.home)
        let hidden = fixture.root.appendingPathComponent("hidden.json")
        try FileManager.default.moveItem(at: fixture.file(tasks), to: hidden)
        let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
        let none = await store.loadTasks(for: fixture.home, mirror: .all)
        XCTAssertTrue(none.isEmpty)
        try FileManager.default.moveItem(at: hidden, to: fixture.file(tasks))
        let before = try Data(contentsOf: fixture.file(tasks))

        await store.saveTasks([chore("Sweep")], for: fixture.home, mirror: .all)

        XCTAssertEqual(try Data(contentsOf: fixture.file(tasks)), before)
        let joined = await store.loadTasks(for: fixture.home, mirror: .all)
        XCTAssertEqual(joined.map(\.name).sorted(), ["Dishes", "Laundry", "Sweep"])
    }

    /// The app is killed after recording the hold and before saving.
    func testASaveThatNeverLandedIsNotJoinedAsDeletions() async throws {
        for hadLocalCopy in [false, true] {
            let fixture = try await fixture()
            let tasks = fixture.path("tasks.json", in: fixture.home)
            let local = fixture.phone.appendingPathComponent(tasks)
            let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
            if hadLocalCopy {
                // Older than iCloud's.
                try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("[]".utf8).write(to: local)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: local.path)
            }
            let loaded = await store.loadTasks(for: fixture.home, mirror: .all)
            XCTAssertEqual(loaded.count, 2)
            try fixture.evict([tasks])
            await store.saveTasks(loaded + [chore("Sweep")], for: fixture.home, mirror: .all)
            try FileManager.default.removeItem(at: local)
            if hadLocalCopy { try Data("[]".utf8).write(to: local) }

            try fixture.download([tasks])
            let next = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
            let joined = await next.loadTasks(for: fixture.home, mirror: .all)
            XCTAssertEqual(joined.map(\.name).sorted(), ["Dishes", "Laundry"])
        }
    }

    /// iCloud's copy can be read but not written, then changes again.
    func testAJoinThatCouldNotReachICloudStartsOver() async throws {
        let fixture = try await fixture()
        let tasks = fixture.path("tasks.json", in: fixture.home)
        let folder = fixture.file(tasks).deletingLastPathComponent().path
        try fixture.evict([tasks])
        let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
        _ = await store.loadTasks(for: fixture.home, mirror: .all)
        await store.saveTasks([chore("Sweep")], for: fixture.home, mirror: .all)
        try fixture.download([tasks])
        let before = try Data(contentsOf: fixture.file(tasks))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        _ = await store.loadTasks(for: fixture.home, mirror: .all)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        XCTAssertEqual(try Data(contentsOf: fixture.file(tasks)), before, "The join must fail for this test to mean anything")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.phone.appendingPathComponent(".cloud-pending/\(tasks)").path))

        let mac = TaskStore(directory: fixture.root.appendingPathComponent("mac"), cloudDirectory: fixture.cloud)
        let theirs = await mac.loadTasks(for: fixture.home, mirror: .all)
        await mac.saveTasks(theirs.filter { $0.name != "Laundry" }, for: fixture.home, mirror: .all)

        let joined = await store.loadTasks(for: fixture.home, mirror: .all)
        XCTAssertEqual(joined.map(\.name).sorted(), ["Dishes", "Sweep"])
    }

    /// A backup restored on the Mac brings another profile. The phone's was
    /// real, so its chores and history aren't handed over.
    func testAProfileReplacedElsewhereDoesNotTakeOverThisUsersChores() async throws {
        let fixture = try await fixture()
        let phone = try await launch(fixture)
        await phone.addCustomTask(chore("Sweep"))
        try fixture.evict(["profile.json"])
        await phone.renameActiveProfile(to: "Alexis")
        let restored = UserProfile(name: "Restored")
        try FileManager.default.removeItem(at: fixture.placeholder("profile.json"))
        try CloudMirror.encoder.encode(restored).write(to: fixture.file("profile.json"))

        let exported = await phone.store.exportBackup(householdId: fixture.home, mirrors: [fixture.home: .all])
        let backup = try XCTUnwrap(TaskStore.decodeBackup(XCTUnwrap(exported)))
        XCTAssertEqual(backup.tasks.first { $0.name == "Sweep" }?.createdBy, fixture.player.id)

        await phone.load()
        XCTAssertEqual(phone.profile.id, restored.id)
        XCTAssertEqual(phone.tasks.first { $0.name == "Sweep" }?.createdBy, fixture.player.id)
        let removed = await phone.store.loadPendingRemovedProfileIDs()
        XCTAssertFalse(removed.contains(fixture.player.id))
        XCTAssertTrue(phone.activeHousehold.members.contains { $0.id == fixture.player.id })
    }

    /// The profile arrived before the index, so it was never a stand-in.
    func testAProfileReadBeforeTheIndexIsNotTakenForAStandIn() async throws {
        let fixture = try await fixture()
        let index = fixture.root.appendingPathComponent("index.json")
        try FileManager.default.moveItem(at: fixture.file("households.json"), to: index)
        let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
        let temporary = Household.newLocal(name: "Temporary", members: [fixture.player])
        await store.saveBootstrapHouseholdIndex(HouseholdIndex(
            households: [temporary], activeHouseholdId: temporary.id, schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        var profile = await store.loadProfile()
        XCTAssertEqual(profile.id, fixture.player.id)
        profile.name = "Alexis"
        await store.saveProfile(profile)
        try fixture.evict(["profile.json"])
        try FileManager.default.moveItem(at: index, to: fixture.file("households.json"))
        _ = await store.loadHouseholdIndex()

        let restored = UserProfile(name: "Restored")
        try FileManager.default.removeItem(at: fixture.placeholder("profile.json"))
        try CloudMirror.encoder.encode(restored).write(to: fixture.file("profile.json"))
        let loaded = await store.loadProfile()
        XCTAssertEqual(loaded.id, restored.id)
        let removed = await store.loadPendingRemovedProfileIDs()
        XCTAssertFalse(removed.contains(fixture.player.id))
    }

    /// The hold on the temporary profile can't be saved.
    func testATemporaryHomeStaysInUseUntilTheSyncedOneCanBeAdopted() async throws {
        let fixture = try await fixture()
        let index = fixture.root.appendingPathComponent("index.json")
        try FileManager.default.moveItem(at: fixture.file("households.json"), to: index)
        let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
        let temporary = Household.newLocal(name: "Temporary", members: [])
        await store.saveBootstrapHouseholdIndex(HouseholdIndex(
            households: [temporary], activeHouseholdId: temporary.id, schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        await store.saveProfile(UserProfile(name: "New"))
        let holds = fixture.phone.appendingPathComponent(".cloud-pending")
        try Data().write(to: holds)
        try FileManager.default.moveItem(at: index, to: fixture.file("households.json"))

        let blocked = await store.loadHouseholdIndex()
        XCTAssertEqual(blocked?.households.map(\.id), [temporary.id])

        try FileManager.default.removeItem(at: holds)
        let adopted = await store.loadHouseholdIndex()
        XCTAssertEqual(adopted?.households.map(\.id), [fixture.home, fixture.cabin])
    }

    func testAnUnreadableHoldStillHolds() async throws {
        let fixture = try await fixture()
        let tasks = fixture.path("tasks.json", in: fixture.home)
        try fixture.evict([tasks])
        let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
        _ = await store.loadTasks(for: fixture.home, mirror: .all)
        await store.saveTasks([chore("Sweep")], for: fixture.home, mirror: .all)
        try fixture.download([tasks])
        let before = try Data(contentsOf: fixture.file(tasks))
        let hold = fixture.phone.appendingPathComponent(".cloud-pending/\(tasks)").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: hold)
        let mine = await store.loadTasks(for: fixture.home, mirror: .all)
        await store.saveTasks(mine + [chore("Mop")], for: fixture.home, mirror: .all)
        XCTAssertEqual(try Data(contentsOf: fixture.file(tasks)), before)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: hold)
        let joined = await store.loadTasks(for: fixture.home, mirror: .all)
        XCTAssertEqual(joined.map(\.name).sorted(), ["Dishes", "Laundry", "Mop", "Sweep"])
    }

    func testAnUnreadableLocalCopyIsNotJoinedAsEmpty() async throws {
        let fixture = try await fixture()
        let tasks = fixture.path("tasks.json", in: fixture.home)
        try fixture.evict([tasks])
        let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
        _ = await store.loadTasks(for: fixture.home, mirror: .all)
        await store.saveTasks([chore("Sweep")], for: fixture.home, mirror: .all)
        try fixture.download([tasks])
        let local = fixture.phone.appendingPathComponent(tasks).path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: local)
        _ = await store.loadTasks(for: fixture.home, mirror: .all)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: local)

        let joined = await store.loadTasks(for: fixture.home, mirror: .all)
        XCTAssertEqual(joined.map(\.name).sorted(), ["Dishes", "Laundry", "Sweep"])
    }

    /// Homes shared before supplies had a private copy keep levels in the
    /// full file until the first save.
    func testAnOlderSupplyFileStillDownloadingIsNotLeftBehind() async throws {
        let fixture = try await fixture()
        let legacy = fixture.path("supply_stock.json", in: fixture.home)
        let store = TaskStore(directory: fixture.phone, cloudDirectory: fixture.cloud)
        try fixture.evict([legacy])
        let missing = await store.missingCloudData(for: fixture.home, mirror: .privateOnly)
        XCTAssertTrue(missing.household)
        _ = await store.loadSupplyStock(for: fixture.home, mirror: .privateOnly, sharedSupplies: ["Soap"])
        await store.saveSupplyStock(["Sponges": .out], for: fixture.home, mirror: .privateOnly, sharedSupplies: ["Soap"])
        try fixture.download([legacy])

        let joined = await store.loadSupplyStock(for: fixture.home, mirror: .privateOnly, sharedSupplies: ["Soap"])
        XCTAssertEqual(joined, ["Soap": .low, "Sponges": .out])
        let saved = try JSONDecoder().decode(
            [String: SupplyStock].self,
            from: Data(contentsOf: fixture.file(fixture.path("private_supply_stock.json", in: fixture.home)))
        )
        XCTAssertEqual(saved, ["Sponges": .out])
    }

    func testADamagedCopyIsKeptAsideWhenItArrives() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let phone = try await launch(fixture)
        await phone.addCustomTask(chore("Sweep"))
        let tasks = fixture.path("tasks.json", in: fixture.home)
        let damaged = Data("{unfinished".utf8)
        try damaged.write(to: fixture.placeholder(tasks))
        try fixture.download(fixture.contents)

        await phone.load()
        await phone.addCustomTask(chore("Mop"))

        XCTAssertEqual(names(phone), ["Mop", "Sweep"])
        XCTAssertEqual(phone.profile.totalXP, 900)
        let folder = fixture.file(tasks).deletingLastPathComponent()
        let kept = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("tasks.json.recovery-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [damaged])
        let other = try await launch(fixture, folder: fixture.root.appendingPathComponent("other"))
        XCTAssertEqual(names(other), ["Mop", "Sweep"])
    }

    /// A shared home's iCloud files hold only its personal records.
    func testPersonalChoresInASharedHomeJoinTheirPrivateCopy() async throws {
        let fixture = try await fixture(shared: true)
        try fixture.evict(fixture.contents)
        let before = try fixture.bytes(fixture.contents)
        let phone = try await launch(fixture)
        await phone.addCustomTask(chore("Mine", personal: true))
        await phone.addCustomTask(chore("Ours"))
        await phone.setSupplyStock("Sponges", stock: .out)
        XCTAssertEqual(try fixture.bytes(fixture.contents), before)

        try fixture.download(fixture.contents)
        await phone.load()
        XCTAssertEqual(names(phone), ["Dishes", "Laundry", "Mine", "Ours"])
        XCTAssertEqual(phone.tasks.filter { !$0.isPersonal }.map(\.name), ["Ours"])
        XCTAssertEqual(phone.supplyStock["Sponges"], .out)
        XCTAssertEqual(phone.profile.id, fixture.player.id)
        let other = try await launch(fixture, folder: fixture.root.appendingPathComponent("other"))
        XCTAssertEqual(names(other), ["Dishes", "Laundry", "Mine"], "Shared chores stay out of iCloud Documents")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.file(fixture.path("tasks.json", in: fixture.home)).path))
    }

    /// An empty-looking home may be full in iCloud, and its user unknown.
    func testAHomeStillDownloadingIsNotReplacedSharedOrJoinedFrom() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let phone = try await launch(fixture)
        phone.editHouseholdIndex { $0.households[0].isOnboardingBootstrap = true }
        XCTAssertTrue(phone.missingCloudData.any)
        XCTAssertFalse(phone.isLocallyPristineOnboardingBootstrap(phone.activeHousehold))
        XCTAssertFalse(phone.activeHouseholdIsUntouchedBootstrap)
        do {
            _ = try await phone.prepareHouseholdShare()
            XCTFail("Chores still downloading would be left out")
        } catch CloudKitSyncError.shareCreationFailed {}
        do {
            try await phone.store.requireReconciledIndexForInvitation()
            XCTFail("The stand-in profile would join instead of the user")
        } catch IncomingHouseholdShareError.awaitingHouseholdIndex {}

        try fixture.download(fixture.contents)
        await phone.load()
        XCTAssertFalse(phone.missingCloudData.any)
        try await phone.store.requireReconciledIndexForInvitation()
    }

    // MARK: - Replacing everything on purpose

    private func backup(_ name: String, profile: UserProfile) -> TaskStore.AppBackup {
        TaskStore.AppBackup(
            version: TaskStore.AppBackup.currentVersion, exported: "2026-12-01T00:00:00Z",
            tasks: [chore(name)], profile: profile, completions: [], supplyStock: ["Soap": .inStock]
        )
    }

    func testARestoredBackupReplacesFilesThatHaveNotDownloaded() async throws {
        for evicted in [true, false] {
            let fixture = try await fixture()
            if evicted { try fixture.evict(fixture.contents) } else { try fixture.setReadable(false, fixture.contents) }
            let phone = try await launch(fixture)
            await phone.addCustomTask(chore("Before the import"))
            var restored = UserProfile(name: "Restored")
            restored.totalXP = 50

            try await phone.importData(backup("From backup", profile: restored), into: phone.activeHousehold)
            await phone.load()

            let other = try await launch(fixture, folder: fixture.root.appendingPathComponent("other"))
            for app in [phone, try await launch(fixture), other] {
                XCTAssertEqual(names(app), ["From backup"])
                XCTAssertEqual(app.supplyStock, ["Soap": .inStock])
                XCTAssertEqual(app.profile.id, restored.id)
                XCTAssertEqual(app.profile.totalXP, 50)
            }
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.placeholder(fixture.path("tasks.json", in: fixture.home)).path
            ))
        }
    }

    func testABackupIsNotRestoredIntoAHomeTheSyncedIndexWillReplace() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents + ["households.json"])
        let phone = try await launch(fixture)
        do {
            try await phone.importData(backup("From backup", profile: UserProfile()), into: phone.activeHousehold)
            XCTFail("The import would be lost when the index arrives")
        } catch BackupImportError.awaitingHouseholds {}
        XCTAssertTrue(phone.tasks.isEmpty)
    }

    func testResetErasesFilesThatHaveNotDownloaded() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let phone = try await launch(fixture)
        await phone.addCustomTask(chore("Sweep"))

        try await phone.resetAll()
        await phone.addCustomTask(chore("After the reset"))
        await phone.load()

        let other = try await launch(fixture, folder: fixture.root.appendingPathComponent("other"))
        for app in [phone, other] {
            XCTAssertEqual(names(app), ["After the reset"])
            XCTAssertEqual(app.profile.id, phone.profile.id)
            XCTAssertEqual(app.profile.totalXP, 0)
        }
        XCTAssertFalse(phone.missingCloudData.any)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.placeholder("profile.json").path))
    }

    /// Exporting reads the joined files, but the open home hasn't loaded them.
    func testExportingBetweenTheDownloadAndTheReloadLosesNothing() async throws {
        let fixture = try await fixture()
        try fixture.evict(fixture.contents)
        let phone = try await launch(fixture)
        await phone.addCustomTask(chore("Sweep"))
        try fixture.download(fixture.contents)

        let data = await phone.exportData()
        let exported = try XCTUnwrap(TaskStore.decodeBackup(try XCTUnwrap(data)))
        XCTAssertEqual(exported.tasks.map(\.name).sorted(), ["Dishes", "Laundry", "Sweep"])
        XCTAssertEqual(exported.profile.id, fixture.player.id)
        XCTAssertEqual(exported.tasks.first { $0.name == "Sweep" }?.createdBy, fixture.player.id)
        await phone.addCustomTask(chore("Mop"))

        try await assertOriginals(fixture, on: phone, chores: ["Dishes", "Laundry", "Mop", "Sweep"])
    }
}
