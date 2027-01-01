import CloudKit
import XCTest
@testable import ADultingHD

/// #272: an action on one device must build on what the user's other device
/// has already saved to iCloud, even before the reload that follows opening
/// the app.
@MainActor
final class UnloadedCloudChangesTests: XCTestCase {
    private let cat = avatarShopItems.first { $0.id == "cat" }!
    private let dog = avatarShopItems.first { $0.id == "dog" }!

    private func chore(_ name: String, personal: Bool = false, supplies: [String] = []) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: nil, frequency: .daily,
            estimatedMinutes: 10, difficulty: .easy, supplies: supplies, isActive: true
        )
        task.isPersonal = personal
        return task
    }

    /// A phone and a Mac that have both loaded the same iCloud folder: an open
    /// home with "Dishes" and "Laundry", a second home "Cabin", 900 XP and
    /// enough coins for one avatar.
    private struct Devices {
        let phone: DataStore
        let mac: DataStore
        let phoneFolder: URL
        let cloud: URL
        let home: UUID
        let cabin: UUID

        func cloudFile(_ name: String) -> URL { cloud.appendingPathComponent(name) }
        func homeFile(_ name: String) -> URL { cloud.appendingPathComponent("households/\(home.uuidString)/\(name)") }
    }

    private func device(
        _ folder: URL, cloud: URL, probe: CloudPathProbe? = nil, invitations: HouseholdInvitationClient = .live
    ) async throws -> DataStore {
        let app = DataStore(
            store: TaskStore(directory: folder, cloudDirectory: cloud, cloudProbe: probe), invitationClient: invitations,
            defaults: try freshPreferences(), widgetDefaults: nil, ckSync: .makeOfflineFixture()
        )
        await app.load()
        return app
    }

    private func devices(shared: Bool = false) async throws -> Devices {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        var player = UserProfile(name: "Alex")
        player.totalXP = 900
        player.coins = cat.cost
        var home = Household.newLocal(name: "Home", members: [player])
        if shared { home.shareRecordName = "share" }
        let cabin = Household.newLocal(name: "Cabin", members: [player])
        let seed = TaskStore(directory: root.appendingPathComponent("seed"), cloudDirectory: cloud)
        await seed.saveHouseholdIndex(HouseholdIndex(
            households: [home, cabin], activeHouseholdId: home.id, schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        await seed.saveProfile(player)
        // A shared home's chores reach each device through CloudKit, so its
        // iCloud folder only seeds the personal ones.
        let tasks = [chore("Dishes", personal: shared, supplies: ["Soap"]), chore("Laundry", personal: shared)]
        await seed.saveTasks(tasks, for: home.id, mirror: home.taskMirror)
        await seed.saveTasks([chore("Chop wood")], for: cabin.id, mirror: .all)

        let phoneFolder = root.appendingPathComponent("phone")
        let devices = Devices(
            phone: try await device(phoneFolder, cloud: cloud),
            mac: try await device(root.appendingPathComponent("mac"), cloud: cloud),
            phoneFolder: phoneFolder, cloud: cloud, home: home.id, cabin: cabin.id
        )
        for app in [devices.phone, devices.mac] {
            XCTAssertEqual(app.tasks.map(\.name), ["Dishes", "Laundry"])
            XCTAssertEqual(app.profile.totalXP, 900)
        }
        return devices
    }

    private func task(_ name: String, in app: DataStore) throws -> HouseholdTask {
        try XCTUnwrap(app.tasks.first { $0.name == name })
    }

    private func complete(_ name: String, on app: DataStore) async throws {
        await app.completeTask(try task(name, in: app))
    }

    private func doMacChores(_ devices: Devices) async throws {
        await devices.mac.addCustomTask(chore("New on Mac"))
        try await complete("Dishes", on: devices.mac)
    }

    private func names(_ app: DataStore) -> [String] { app.tasks.map(\.name).sorted() }
    private func completed(_ app: DataStore) -> [String] { app.completions.map(\.taskName).sorted() }
    private func earnedXP(_ app: DataStore) -> Int {
        app.completions.reduce(0) { $0 + $1.totalXP + $1.periodBonusTotal }
    }

    private func needsReload(_ app: DataStore) async -> Bool {
        await app.store.claimUnloadedCloudChanges(active: app.activeHouseholdId, mirrors: app.householdIndex.taskMirrors)
    }

    // MARK: - Two devices

    func testCompletingAChoreKeepsWhatTheOtherDeviceDid() async throws {
        let devices = try await devices()
        try await doMacChores(devices)

        try await complete("Laundry", on: devices.phone)

        await devices.phone.load()
        await devices.mac.load()
        for app in [devices.phone, devices.mac] {
            XCTAssertEqual(completed(app), ["Dishes", "Laundry"])
            XCTAssertEqual(names(app), ["Dishes", "Laundry", "New on Mac"])
            XCTAssertEqual(app.profile.totalXP, 900 + earnedXP(app))
            XCTAssertEqual(app.profile.totalTasksCompleted, 2)
            XCTAssertNotNil(try task("Dishes", in: app).lastCompleted)
        }
    }

    func testBuyingAnAvatarKeepsWhatTheOtherDeviceDid() async throws {
        let devices = try await devices()
        try await doMacChores(devices)

        await devices.phone.purchaseAvatarItem(cat)

        await devices.phone.load()
        await devices.mac.load()
        for app in [devices.phone, devices.mac] {
            XCTAssertEqual(completed(app), ["Dishes"])
            XCTAssertEqual(names(app), ["Dishes", "Laundry", "New on Mac"])
            XCTAssertEqual(app.profile.totalXP, 900 + earnedXP(app))
            XCTAssertTrue(app.profile.avatarState.owns(cat.id))
            XCTAssertEqual(app.profile.coins, app.completions.reduce(0) { $0 + $1.totalXP }, "The cat took all the earlier coins")
        }
    }

    func testAPurchaseIsCheckedAgainstTheCoinsLeftByTheOtherDevice() async throws {
        let devices = try await devices()
        await devices.mac.purchaseAvatarItem(cat)

        await devices.phone.purchaseAvatarItem(dog)
        XCTAssertFalse(devices.phone.profile.avatarState.owns(dog.id), "The Mac already spent the coins")
        XCTAssertEqual(devices.phone.profile.coins, 0)

        // Already bought there: wear it without paying again.
        await devices.phone.purchaseAvatarItem(cat)
        XCTAssertTrue(devices.phone.profile.avatarState.owns(cat.id))
        XCTAssertEqual(devices.phone.profile.avatarState.equipped(slot: .character), cat.id)
        XCTAssertEqual(devices.phone.profile.coins, 0)
    }

    func testSwitchingHomesKeepsWhatTheOtherDeviceDid() async throws {
        let devices = try await devices()
        try await doMacChores(devices)

        await devices.phone.switchHousehold(to: devices.cabin)
        XCTAssertEqual(names(devices.phone), ["Chop wood"])
        await devices.phone.switchHousehold(to: devices.home)

        await devices.phone.load()
        await devices.mac.load()
        for app in [devices.phone, devices.mac] {
            XCTAssertEqual(app.activeHouseholdId, devices.home)
            XCTAssertEqual(completed(app), ["Dishes"])
            XCTAssertEqual(names(app), ["Dishes", "Laundry", "New on Mac"])
            XCTAssertEqual(app.profile.totalXP, 900 + earnedXP(app))
        }
    }

    /// Every other action that saves, each on a fresh pair of devices.
    func testEveryActionKeepsWhatTheOtherDeviceDid() async throws {
        let actions: [(name: String, run: @MainActor (Devices) async throws -> Void)] = [
            ("undo", { d in
                let mine = try XCTUnwrap(d.phone.completions.first { $0.taskName == "Laundry" })
                await d.phone.uncompleteTask(mine)
                XCTAssertFalse(d.phone.completions.contains { $0.id == mine.id })
            }),
            ("pause", { d in await d.phone.toggleTask(try self.task("Laundry", in: d.phone)) }),
            ("edit", { d in
                var laundry = try self.task("Laundry", in: d.phone)
                laundry.description = "Whites"
                await d.phone.updateTask(laundry)
            }),
            ("reschedule", { d in
                await d.phone.rescheduleTask(try self.task("Laundry", in: d.phone), to: Date().addingTimeInterval(3 * 86_400))
            }),
            ("add", { d in await d.phone.addCustomTask(self.chore("New on phone")) }),
            ("starter chores", { d in
                await d.phone.seedOnboardingTasks(recommendedTasks: [], customTasks: [self.chore("Starter")])
            }),
            ("delete", { d in await d.phone.deleteTask(try self.task("Laundry", in: d.phone)) }),
            ("supply", { d in await d.phone.setSupplyStock("Soap", stock: .low) }),
            ("grant avatar", { d in await d.phone.grantAvatarItem(self.cat) }),
            ("equip avatar", { d in await d.phone.equipAvatarItem(avatarShopItems[0]) }),
            ("unlock achievements", { d in await d.phone.unlockEarnedAchievements() }),
            ("rename player", { d in await d.phone.renameActiveProfile(to: "Sam") }),
            ("rename home", { d in await d.phone.renameHousehold(d.home, to: "Flat") }),
            ("create home", { d in await d.phone.createHousehold(name: "Shed") }),
            ("delete home", { d in try await d.phone.deleteHousehold(d.cabin) })
        ]
        for (name, run) in actions {
            let devices = try await devices()
            try await complete("Laundry", on: devices.phone)
            await devices.mac.load()
            try await doMacChores(devices)
            await devices.mac.setSupplyStock("Mac supply", stock: .out)
            let xp = devices.mac.profile.totalXP
            // A home added last, so the index changed on both devices.
            await devices.mac.createHousehold(name: "Boat")

            try await run(devices)

            let fresh = try await device(devices.phoneFolder.appendingPathComponent("relaunch"), cloud: devices.cloud)
            if fresh.activeHouseholdId != devices.home { await fresh.switchHousehold(to: devices.home) }
            XCTAssertTrue(fresh.completions.contains { $0.taskName == "Dishes" }, name)
            XCTAssertTrue(names(fresh).contains("New on Mac"), name)
            XCTAssertEqual(fresh.supplyStock["Mac supply"], .out, name)
            XCTAssertTrue(fresh.listHouseholds().contains { $0.name == "Boat" }, name)
            if name != "undo" { XCTAssertEqual(fresh.profile.totalXP, xp, name) }
        }
    }

    /// A shared home keeps its personal records in `private_*.json`.
    func testAPersonalChoreInASharedHomeKeepsWhatTheOtherDeviceDid() async throws {
        let devices = try await devices(shared: true)
        await devices.mac.addCustomTask(chore("New on Mac", personal: true))
        try await complete("Dishes", on: devices.mac)

        try await complete("Laundry", on: devices.phone)

        await devices.mac.load()
        for app in [devices.phone, devices.mac] {
            XCTAssertEqual(completed(app), ["Dishes", "Laundry"])
            XCTAssertEqual(names(app), ["Dishes", "Laundry", "New on Mac"])
            XCTAssertEqual(app.profile.totalXP, 900 + earnedXP(app))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: devices.homeFile("tasks.json").path))
    }

    /// A pull saves the index and personal records after a long fetch.
    func testACloudKitPullKeepsWhatTheOtherDeviceSavedMeanwhile() async throws {
        let devices = try await devices(shared: true)
        await devices.mac.addCustomTask(chore("New on Mac", personal: true))
        await devices.mac.createHousehold(name: "Boat")
        let housemate = UserProfile(name: "Kim")

        await devices.phone.applyCloudKitPayloadWhileSerialized(
            CloudKitPayload(tasks: [chore("Shared")], completions: [], profiles: [housemate], inviterName: nil, supplyStock: [:]),
            for: devices.phone.activeHousehold
        )

        XCTAssertEqual(names(devices.phone), ["Dishes", "Laundry", "New on Mac", "Shared"])
        await devices.mac.load()
        XCTAssertEqual(devices.mac.listHouseholds().map(\.name), ["Home", "Cabin", "Boat"])
        XCTAssertTrue(devices.mac.listHouseholds()[0].members.contains { $0.id == housemate.id })
    }

    /// Joining waits on the network between reading the index and saving it.
    func testJoiningAHomeKeepsWhatTheOtherDeviceSavedMeanwhile() async throws {
        let devices = try await devices()
        let client = HouseholdInvitationClient(
            prepare: {},
            fetch: { _ in
                try await self.complete("Dishes", on: devices.mac)
                await devices.mac.createHousehold(name: "Boat")
                return CloudKitPayload(tasks: [], completions: [], profiles: [], inviterName: "Kim")
            },
            upload: { _, _, _ in }
        )
        let phone = try await device(devices.phoneFolder, cloud: devices.cloud, invitations: client)
        let info = HouseholdShareInfo(shareRecordName: "share-1", zoneName: "zone", ownerUserRecordName: "kim",
                                      title: "Maple House", inviterName: "Kim")
        phone.stageHouseholdInvitation(info: info) { info }

        try await phone.acceptPendingHouseholdInvitation(id: info.invitationID)

        await devices.mac.load()
        for app in [phone, devices.mac] {
            XCTAssertEqual(app.listHouseholds().map(\.name), ["Home", "Cabin", "Boat", "Maple House"])
            XCTAssertEqual(completed(app), ["Dishes"])
            XCTAssertEqual(app.profile.totalXP, 900 + earnedXP(app))
        }
        XCTAssertEqual(phone.activeHousehold.name, "Maple House")
    }

    /// Once sharing ends, the full iCloud files count again. Ones left from
    /// before the home was shared are older than what this device holds.
    func testFilesFromBeforeSharingDoNotReplaceTheHomeWhenSharingEnds() async throws {
        let devices = try await devices(shared: true)
        await devices.mac.store.saveTasks([chore("Before sharing")], for: devices.home, mirror: .all)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: devices.homeFile("tasks.json").path)

        await devices.phone.keepPrivateCopy(of: devices.home)
        try await complete("Laundry", on: devices.phone)

        XCTAssertEqual(names(devices.phone), ["Dishes", "Laundry"])
    }

    /// The files it disregards are that home's own. Anything else another
    /// device saves while sharing changes still loads.
    func testASharingChangeDoesNotHideOtherChanges() async throws {
        let devices = try await devices(shared: true)
        try await complete("Dishes", on: devices.mac)

        await devices.phone.saveSharingChangeWhileSerialized(of: devices.home)
        try await complete("Laundry", on: devices.phone)

        XCTAssertEqual(completed(devices.phone), ["Dishes", "Laundry"])
        XCTAssertEqual(devices.phone.profile.totalXP, 900 + earnedXP(devices.phone))
    }

    func testATapInAHomeTheOtherDeviceRemovedIsNotAppliedElsewhere() async throws {
        let devices = try await devices()
        let laundry = try task("Laundry", in: devices.phone)
        try await devices.mac.deleteHousehold(devices.home)

        await devices.phone.completeTask(laundry)

        XCTAssertEqual(devices.phone.activeHouseholdId, devices.cabin)
        XCTAssertEqual(names(devices.phone), ["Chop wood"])
        XCTAssertTrue(devices.phone.completions.isEmpty)
        XCTAssertEqual(devices.phone.profile.totalXP, 900)
    }

    func testPausingAChoreTheOtherDevicePausedLeavesItPaused() async throws {
        let devices = try await devices()
        await devices.mac.toggleTask(try task("Laundry", in: devices.mac))

        let seen = try task("Laundry", in: devices.phone)
        await devices.phone.toggleTask(seen)
        XCTAssertFalse(try task("Laundry", in: devices.phone).isActive)
        // The same, when the change had loaded behind an open menu.
        await devices.phone.toggleTask(seen)
        XCTAssertFalse(try task("Laundry", in: devices.phone).isActive)
    }

    // MARK: - Edit form

    func testAnEditFormOpenedBeforeACompletionKeepsIt() async throws {
        let devices = try await devices()
        // Moved once, so completing it uses that date up.
        let laundry = try task("Laundry", in: devices.mac)
        await devices.mac.rescheduleTask(laundry, to: Date().addingTimeInterval(86_400))
        await devices.phone.load()
        let opened = try task("Laundry", in: devices.phone)
        XCTAssertNotNil(opened.scheduledOverrideDate)
        // The second completion is the newest, and used up no date.
        try await complete("Laundry", on: devices.mac)
        let start = Date()
        await devices.mac.completeTask(try task("Laundry", in: devices.mac), at: start.addingTimeInterval(5))
        let completedAt = try XCTUnwrap(devices.mac.completions.map(\.completedAt).max())

        var form = opened
        form.description = "Whites only"
        await devices.phone.updateTask(form, from: opened)

        await devices.mac.load()
        for app in [devices.phone, devices.mac] {
            let saved = try task("Laundry", in: app)
            XCTAssertEqual(saved.description, "Whites only")
            XCTAssertEqual(try XCTUnwrap(saved.lastCompleted).timeIntervalSince(completedAt), 0, accuracy: 1)
            XCTAssertNil(saved.scheduledOverrideDate, "The date the completion used up must not make it due again")
            XCTAssertEqual(completed(app), ["Laundry", "Laundry"])
        }
    }

    func testAnEditFormChangesOnlyWhatWasEditedInIt() async throws {
        let devices = try await devices()
        let opened = try task("Laundry", in: devices.phone)
        let before = try task("Laundry", in: devices.mac)
        var elsewhere = before
        elsewhere.isPersonal = true
        elsewhere.isActive = false
        elsewhere.frequency = .weekly
        elsewhere.scheduledWeekdays = [3]
        elsewhere.supplies = ["Bleach"]
        await devices.mac.updateTask(elsewhere, from: before)

        var form = opened
        form.description = "Whites only"
        form.supplies = ["Soap"]
        // Without the opening copy, the baseline is the task before the reload.
        await devices.phone.updateTask(form)

        let saved = try task("Laundry", in: devices.phone)
        XCTAssertEqual(saved.description, "Whites only")
        XCTAssertEqual(saved.supplies, ["Soap"], "An edit wins over a change to the same field")
        XCTAssertTrue(saved.isPersonal, "The form must not share a chore made personal meanwhile")
        XCTAssertFalse(saved.isActive)
        XCTAssertEqual(saved.frequency, .weekly)
        XCTAssertEqual(saved.scheduledWeekdays, [3])

        // A form still open after the reload has its opening copy.
        form.description = "Whites and towels"
        await devices.phone.updateTask(form, from: opened)
        let savedAgain = try task("Laundry", in: devices.phone)
        XCTAssertEqual(savedAgain.description, "Whites and towels")
        XCTAssertTrue(savedAgain.isPersonal)
        XCTAssertEqual(savedAgain.scheduledWeekdays, [3])
    }

    func testAnEditFormOpenedBeforeAnUndoKeepsTheRestoredDate() async throws {
        let devices = try await devices()
        await devices.mac.rescheduleTask(try task("Laundry", in: devices.mac), to: Date().addingTimeInterval(86_400))
        let date = try XCTUnwrap(task("Laundry", in: devices.mac).scheduledOverrideDate)
        try await complete("Laundry", on: devices.mac)
        await devices.phone.load()
        let opened = try task("Laundry", in: devices.phone)
        XCTAssertNil(opened.scheduledOverrideDate)
        await devices.mac.uncompleteTask(try XCTUnwrap(devices.mac.completions.first))

        var form = opened
        form.description = "Whites only"
        await devices.phone.updateTask(form, from: opened)

        let saved = try task("Laundry", in: devices.phone)
        XCTAssertEqual(saved.description, "Whites only")
        XCTAssertNil(saved.lastCompleted)
        // Saved as a day, so the time may differ.
        XCTAssertTrue(Calendar.current.isDate(try XCTUnwrap(saved.scheduledOverrideDate), inSameDayAs: date))
    }

    func testAnEditFormKeepsADueDateChosenInIt() async throws {
        let devices = try await devices()
        let opened = try task("Laundry", in: devices.phone)
        try await complete("Laundry", on: devices.phone)
        let chosen = Calendar.current.startOfDay(for: Date().addingTimeInterval(5 * 86_400))
        var form = opened
        form.frequency = .unscheduled
        form.scheduledOverrideDate = chosen

        await devices.phone.updateTask(form, from: opened)

        let saved = try task("Laundry", in: devices.phone)
        XCTAssertNotNil(saved.lastCompleted)
        XCTAssertEqual(saved.scheduledOverrideDate, chosen)
    }

    // MARK: - When not to reload

    func testAnActionWithNoICloudChangeDoesNotReload() async throws {
        let phone = try await devices().phone
        // Only in memory: a reload would put the saved text back.
        let marker = "Only in memory"
        func mark() throws {
            let position = try XCTUnwrap(phone.tasks.firstIndex { $0.name == "Dishes" })
            phone.tasks[position].description = marker
        }
        let laundry = try task("Laundry", in: phone)
        let actions: [(name: String, run: @MainActor () async throws -> Void)] = [
            ("complete", { await phone.completeTask(laundry) }),
            ("undo", { await phone.uncompleteTask(try XCTUnwrap(phone.completions.first)) }),
            ("supply", { await phone.setSupplyStock("Soap", stock: .low) }),
            ("purchase", { await phone.purchaseAvatarItem(self.cat) }),
            ("add", { await phone.addCustomTask(self.chore("Another")) }),
            ("rename home", { await phone.renameHousehold(phone.activeHouseholdId, to: "Flat") })
        ]
        for (name, run) in actions {
            try mark()
            try await run()
            XCTAssertEqual(try task("Dishes", in: phone).description, marker, name)
            let reloads = await needsReload(phone)
            XCTAssertFalse(reloads, "\(name): this device's own writes are not changes from elsewhere")
        }
        // Each home's files count as known once they're loaded or created.
        await phone.switchHousehold(to: phone.listHouseholds()[1].id)
        var reloads = await needsReload(phone)
        XCTAssertFalse(reloads)
        await phone.createHousehold(name: "Shed")
        reloads = await needsReload(phone)
        XCTAssertFalse(reloads)
    }

    func testOneChangeAsksForOneReloadEvenWhenItCannotBeUsed() async throws {
        let devices = try await devices()
        // Older than the local copy, so a load keeps the local one.
        try await complete("Laundry", on: devices.phone)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: devices.cloudFile("profile.json").path)
        var reloads = await needsReload(devices.phone)
        XCTAssertTrue(reloads)
        reloads = await needsReload(devices.phone)
        XCTAssertFalse(reloads)

        // Damaged: what's in memory is kept, and later changes still load.
        try Data("{unfinished".utf8).write(to: devices.cloudFile("profile.json"))
        reloads = await needsReload(devices.phone)
        XCTAssertFalse(reloads)
        reloads = await needsReload(devices.phone)
        XCTAssertFalse(reloads)
        await devices.mac.setSupplyStock("Soap", stock: .out)
        reloads = await needsReload(devices.phone)
        XCTAssertTrue(reloads)
    }

    /// The phone has only ever read iCloud's copies, and one is evicted.
    func testAnEvictedFileIsNeitherLoadedAsEmptyNorWrittenOver() async throws {
        let devices = try await devices()
        let tasks = devices.homeFile("tasks.json"), placeholder = devices.homeFile(".tasks.json.icloud")
        try FileManager.default.moveItem(at: tasks, to: placeholder)
        let unchanged = await needsReload(devices.phone)
        XCTAssertFalse(unchanged, "A missing file is no change")
        var player = devices.mac.profile
        player.totalXP = 1_000
        await devices.mac.store.saveProfile(player)

        await devices.phone.addCustomTask(chore("New on phone"))
        XCTAssertEqual(names(devices.phone), ["Dishes", "Laundry", "New on phone"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: tasks.path), "The evicted copy isn't replaced (#273)")

        // Everything in memory is now saved here, so a reload is safe again.
        await devices.phone.renameActiveProfile(to: "Sam")
        XCTAssertEqual(names(devices.phone), ["Dishes", "Laundry", "New on phone"])
        XCTAssertEqual(devices.phone.profile.totalXP, 1_000)
    }

    /// A save that has to replace a copy it couldn't load keeps it.
    func testACopyThatCannotBeLoadedBesideAnEvictedFileIsKept() async throws {
        let devices = try await devices()
        try FileManager.default.moveItem(at: devices.homeFile("tasks.json"), to: devices.homeFile(".tasks.json.icloud"))
        var player = devices.mac.profile
        player.totalXP = 1_000
        await devices.mac.store.saveProfile(player)
        let macProfile = try Data(contentsOf: devices.cloudFile("profile.json"))

        await devices.phone.renameActiveProfile(to: "Sam")
        let kept = try FileManager.default.contentsOfDirectory(at: devices.cloud, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("profile.json.recovery-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [macProfile])
    }

    func testAStalledICloudIsNotTouched() async throws {
        let gate = DispatchSemaphore(value: 0)
        addTeardownBlock { gate.signal() }
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        let index = TestFixtures.householdIndex(named: "Home")
        await TaskStore(directory: root.appendingPathComponent("phone"), cloudDirectory: cloud).saveHouseholdIndex(index)
        let probe = CloudPathProbe(timeout: .milliseconds(50), touch: { _ in gate.wait(); gate.signal() }, onRecover: {})
        let phone = try await device(root.appendingPathComponent("phone"), cloud: cloud, probe: probe)
        // Another device's copy, which only a stalled folder could show.
        await TaskStore(directory: root.appendingPathComponent("mac"), cloudDirectory: cloud)
            .saveTasks([chore("New on Mac")], for: index.activeHouseholdId, mirror: .all)

        let reloads = await needsReload(phone)
        XCTAssertFalse(reloads)
        await phone.addCustomTask(chore("New on phone"))
        XCTAssertEqual(names(phone), ["New on phone"])
    }

    /// A first-launch home gives way to the synced one; nothing done in it is
    /// written over the synced files.
    func testAnActionInAnUnreconciledFirstLaunchHomeAdoptsTheSyncedOne() async throws {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        let phone = try await device(root.appendingPathComponent("phone"), cloud: cloud)
        let waiting = await phone.store.isAwaitingCloudReconciliation
        XCTAssertTrue(waiting)
        var player = UserProfile(name: "Alex")
        player.totalXP = 900
        let home = Household.newLocal(name: "Home", members: [player])
        let mac = TaskStore(directory: root.appendingPathComponent("mac"), cloudDirectory: cloud)
        await mac.saveProfile(player)
        await mac.saveTasks([chore("Dishes")], for: home.id, mirror: .all)
        await mac.saveHouseholdIndex(HouseholdIndex(
            households: [home], activeHouseholdId: home.id, schemaVersion: HouseholdIndex.currentSchemaVersion
        ))

        await phone.addCustomTask(chore("Too early"))
        XCTAssertEqual(phone.activeHouseholdId, home.id)
        XCTAssertEqual(names(phone), ["Dishes"])
        XCTAssertEqual(phone.profile.totalXP, 900)
        await phone.addCustomTask(chore("In the right home"))
        XCTAssertEqual(names(phone), ["Dishes", "In the right home"])
    }

    /// Exporting reads the newest files but leaves the open workspace as is.
    func testExportingDoesNotHideAChangeFromTheNextAction() async throws {
        let devices = try await devices()
        try await doMacChores(devices)
        let backup = await devices.phone.exportData()
        XCTAssertNotNil(backup)

        try await complete("Laundry", on: devices.phone)

        XCTAssertEqual(completed(devices.phone), ["Dishes", "Laundry"])
        XCTAssertEqual(names(devices.phone), ["Dishes", "Laundry", "New on Mac"])
    }
}
