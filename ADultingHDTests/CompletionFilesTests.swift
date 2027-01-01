import XCTest
@testable import ADultingHD

/// Each household keeps its own completion history (#110 step 3).
final class CompletionFilesTests: XCTestCase {
    private let home = UUID()

    private func completion(_ name: String, task: UUID = UUID(), household: UUID?) -> TaskCompletion {
        TestFixtures.completion(taskId: task, taskName: name, householdId: household)
    }

    private func roots() throws -> (local: URL, cloud: URL) {
        let root = try temporaryDirectory()
        return (root.appendingPathComponent("local"), root.appendingPathComponent("cloud"))
    }

    private func decoded<Value: Decodable>(_ url: URL, as type: Value.Type = [TaskCompletion].self) throws -> Value {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(contentsOf: url))
    }

    private func householdFile(_ name: String, in root: URL, of household: UUID? = nil) -> URL {
        root.appendingPathComponent("households/\((household ?? home).uuidString)/\(name)")
    }

    func testTheFirstSaveMovesAHouseholdsHistoryOutOfTheGlobalFile() async throws {
        let (local, cloud) = try roots()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let dishes = completion("Dishes", household: home)
        let orphan = completion("Gone", household: nil)
        // As builds before the split wrote it.
        await store.saveCompletions([dishes, orphan], mirrors: [:])

        let loaded = await store.loadCompletions(mirrors: [home: .all])
        XCTAssertEqual(Set(loaded.map(\.id)), [dishes.id, orphan.id])

        await store.saveCompletions(loaded, mirrors: [home: .all])

        XCTAssertEqual(try decoded(householdFile("completions.json", in: local)).map(\.id), [dishes.id])
        XCTAssertEqual(try decoded(householdFile("completions.json", in: cloud)).map(\.id), [dishes.id])
        XCTAssertEqual(try decoded(local.appendingPathComponent("completions.json")).map(\.id), [orphan.id])
        XCTAssertEqual(Set(try decoded(local.appendingPathComponent("completions.json.pre-split")).map(\.id)),
                       [dishes.id, orphan.id], "The pre-split history is kept once")
    }

    func testAnOldGlobalCopyCannotBringBackAnUndoneCompletion() async throws {
        let (local, cloud) = try roots()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let kept = completion("Dishes", household: home)
        let undone = completion("Laundry", household: home)
        await store.saveCompletions([kept], mirrors: [home: .all])
        // An older build on another device still writes everything globally.
        await store.saveCompletions([kept, undone], mirrors: [:])

        let loaded = await store.loadCompletions(mirrors: [home: .all])

        XCTAssertEqual(loaded.map(\.id), [kept.id])
    }

    func testASharedHouseholdMirrorsOnlyPrivateHistory() async throws {
        let (local, cloud) = try roots()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let journal = UUID()
        let shared = completion("Dishes", household: home)
        var personal = completion("Journal", task: journal, household: home)
        personal.isPersonal = true

        await store.saveCompletions([shared, personal], mirrors: [home: .privateOnly])

        XCTAssertEqual(try decoded(householdFile("private_completions.json", in: cloud)).map(\.id), [personal.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: householdFile("completions.json", in: cloud).path))
        let loaded = await store.loadCompletions(mirrors: [home: .privateOnly])
        XCTAssertEqual(Set(loaded.map(\.id)), [shared.id, personal.id])
    }

    /// The completions-file half of the same-Apple-ID hazard: device B's
    /// pull removed completions device A made personal, and B's save must
    /// not replace A's newer private history.
    func testASaveWithUnchangedPrivateHistoryKeepsANewerPrivateCopy() async throws {
        let (local, cloud) = try roots()
        let deviceB = TaskStore(directory: local, cloudDirectory: cloud)
        let dishes = completion("Dishes", household: home)
        var journal = completion("Journal", household: home)
        await deviceB.saveCompletions([dishes, journal], mirrors: [home: .privateOnly])
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-120)],
                                              ofItemAtPath: householdFile("completions.json", in: local).path)

        journal.isPersonal = true
        await TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("a"), cloudDirectory: cloud)
            .saveCompletions([dishes, journal], mirrors: [home: .privateOnly])
        await deviceB.saveCompletions([dishes], mirrors: [home: .privateOnly])

        XCTAssertEqual(try decoded(householdFile("private_completions.json", in: cloud)).map(\.id), [journal.id])
        let loaded = await deviceB.loadCompletions(mirrors: [home: .privateOnly])
        XCTAssertEqual(Set(loaded.map(\.id)), [dishes.id, journal.id])
        XCTAssertEqual(loaded.first { $0.id == journal.id }?.isPersonal, true)
    }

    /// Before completions carried `isPersonal`, the private iCloud copy held
    /// the history of tasks kept private by id. Everything in it is private.
    func testAnOlderPrivateCopysHistoryLoadsAsPersonal() async throws {
        let (local, cloud) = try roots()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let journal = completion("Journal", household: home)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let file = householdFile("private_completions.json", in: cloud)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode([journal]).write(to: file)

        let loaded = await store.loadCompletions(mirrors: [home: .privateOnly])

        XCTAssertEqual(loaded.map(\.id), [journal.id])
        XCTAssertEqual(loaded.first?.isPersonal, true)
    }

    func testHistoryStillDownloadingStaysInTheGlobalFile() async throws {
        let (local, cloud) = try roots()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        let dishes = completion("Dishes", household: home)
        await store.saveCompletions([dishes], mirrors: [:])
        let placeholder = householdFile(".completions.json.icloud", in: cloud)
        try FileManager.default.createDirectory(at: placeholder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: placeholder)

        let loaded = await store.loadCompletions(mirrors: [home: .all])
        XCTAssertEqual(loaded.map(\.id), [dishes.id])
        await store.saveCompletions(loaded, mirrors: [home: .all])

        XCTAssertFalse(FileManager.default.fileExists(atPath: householdFile("completions.json", in: local).path),
                       "An empty file must not replace history that hasn't downloaded")
        XCTAssertEqual(try decoded(local.appendingPathComponent("completions.json")).map(\.id), [dishes.id])
    }

    // MARK: - Completed while history was downloading (#275)

    private func encoded(_ completions: [TaskCompletion], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(completions).write(to: url)
    }

    /// Leaves only a placeholder for a home's iCloud history. The returned
    /// closure downloads it, holding `history`.
    private func pendingDownload(
        of history: [TaskCompletion], in cloud: URL, named name: String = "completions.json", for household: UUID? = nil
    ) throws -> () throws -> Void {
        let placeholder = householdFile(".\(name).icloud", in: cloud, of: household)
        try FileManager.default.createDirectory(at: placeholder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: placeholder)
        return {
            try FileManager.default.removeItem(at: placeholder)
            try self.encoded(history, to: self.householdFile(name, in: cloud, of: household))
        }
    }

    /// Loads, applies `change` and saves, as the app does for a tap.
    private func edit(
        _ store: TaskStore, mirrors: [UUID: TaskMirror], _ change: (inout [TaskCompletion]) -> Void
    ) async {
        var completions = await store.loadCompletions(mirrors: mirrors)
        change(&completions)
        await store.saveCompletions(completions, mirrors: mirrors)
    }

    private func names(_ store: TaskStore, mirrors: [UUID: TaskMirror]) async -> [String] {
        await store.loadCompletions(mirrors: mirrors).map(\.taskName).sorted()
    }

    private func assertDeferredCompletionSurvives(relaunching: Bool, line: UInt = #line) async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        var store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) { $0.append(completion("Dishes", household: home)) }

        if relaunching { store = TaskStore(directory: local, cloudDirectory: cloud) }
        try download()

        var loaded = await names(store, mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"], line: line)
        await edit(store, mirrors: mirrors) { _ in }
        loaded = await names(TaskStore(directory: local, cloudDirectory: cloud), mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"], line: line)
        XCTAssertEqual(try decoded(householdFile("completions.json", in: cloud)).count, 2, line: line)
    }

    func testACompletionMadeWhileHistoryDownloadsSurvivesTheDownload() async throws {
        try await assertDeferredCompletionSurvives(relaunching: false)
    }

    func testADeferredCompletionSurvivesARelaunchBeforeTheDownload() async throws {
        try await assertDeferredCompletionSurvives(relaunching: true)
    }

    /// The save is based on a load that didn't have the history yet.
    func testADownloadBetweenALoadAndASaveLosesNothing() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        var completions = await store.loadCompletions(mirrors: mirrors)
        try download()

        completions.append(completion("Dishes", household: home))
        await store.saveCompletions(completions, mirrors: mirrors)

        XCTAssertEqual(try decoded(householdFile("completions.json", in: cloud)).map(\.taskName), ["Older"])
        let loaded = await names(TaskStore(directory: local, cloudDirectory: cloud), mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
    }

    /// Another device that has the history rewrites the global file without
    /// this one's deferred completions.
    func testADeferredCompletionSurvivesAnotherDeviceRewritingTheGlobalFile() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) { $0.append(completion("Dishes", household: home)) }

        try encoded([], to: cloud.appendingPathComponent("completions.json"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: cloud.appendingPathComponent("completions.json").path)
        try download()

        let loaded = await names(store, mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
    }

    func testACompletionUndoneWhileHistoryDownloadsStaysUndone() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) {
            $0 += [completion("Dishes", household: home), completion("Laundry", household: home)]
        }
        await edit(store, mirrors: mirrors) { $0.removeAll { $0.taskName == "Laundry" } }

        let relaunched = TaskStore(directory: local, cloudDirectory: cloud)
        try download()
        await edit(relaunched, mirrors: mirrors) { _ in }

        let loaded = await names(relaunched, mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
    }

    /// Only what was added while waiting is kept: an old global copy may
    /// hold completions the downloading history has since undone.
    func testADownloadDoesNotBringBackAnOldGlobalCopysCompletions() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        try encoded([completion("Undone", household: home)], to: cloud.appendingPathComponent("completions.json"))
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) { $0.append(completion("Dishes", household: home)) }

        try download()

        let loaded = await names(store, mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
    }

    func testAFailedSaveKeepsADeferredCompletion() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) { $0.append(completion("Dishes", household: home)) }
        try download()

        let folder = householdFile("", in: local)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func setPermissions(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
        }
        try setPermissions(0o500)
        defer { try? setPermissions(0o700) }
        var completions = await store.loadCompletions(mirrors: mirrors)
        let saved = await store.saveCompletions(completions, mirrors: mirrors)
        XCTAssertFalse(saved)
        completions = await TaskStore(directory: local, cloudDirectory: cloud).loadCompletions(mirrors: mirrors)
        XCTAssertEqual(completions.map(\.taskName).sorted(), ["Dishes", "Older"])

        try setPermissions(0o700)
        await edit(store, mirrors: mirrors) { _ in }
        let loaded = await names(TaskStore(directory: local, cloudDirectory: cloud), mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
    }

    func testOnlyTheDownloadingHouseholdsCompletionsAreDeferred() async throws {
        let (local, cloud) = try roots()
        let cabin = UUID()
        let mirrors: [UUID: TaskMirror] = [home: .privateOnly, cabin: .all]
        var older = completion("Older", household: home)
        older.isPersonal = true
        let download = try pendingDownload(of: [older], in: cloud, named: "private_completions.json")
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        var journal = completion("Journal", household: home)
        journal.isPersonal = true
        await edit(store, mirrors: mirrors) {
            $0 += [journal, completion("Dishes", household: home), completion("Firewood", household: cabin)]
        }
        await edit(store, mirrors: mirrors) { $0.removeAll { $0.taskName == "Firewood" } }

        try download()
        await edit(store, mirrors: mirrors) { _ in }

        let loaded = await names(TaskStore(directory: local, cloudDirectory: cloud), mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Journal", "Older"])
    }

    /// An evicted iCloud copy of history this device already has.
    func testEditsWhileAnEvictedHistoryDownloadsAreKept() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let older = completion("Older", household: home)
        let undone = completion("Laundry", household: home)
        var store = TaskStore(directory: local, cloudDirectory: cloud)
        await store.saveCompletions([older, undone], mirrors: mirrors)
        try FileManager.default.removeItem(at: householdFile("completions.json", in: cloud))
        let download = try pendingDownload(of: [older, undone], in: cloud)
        store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) {
            $0.removeAll { $0.id == undone.id }
            $0.append(completion("Dishes", household: home))
        }

        var loaded = await names(store, mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
        try download()
        loaded = await names(store, mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
    }

    func testRemovingAHouseholdErasesOnlyItsDeferredCompletions() async throws {
        struct DeviceState: Decodable { let deferredCompletions: [TaskCompletion]? }
        let (local, cloud) = try roots()
        let cabin = UUID()
        let mirrors: [UUID: TaskMirror] = [home: .all, cabin: .all]
        _ = try pendingDownload(of: [], in: cloud)
        _ = try pendingDownload(of: [], in: cloud, for: cabin)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) {
            $0 += [completion("Dishes", household: home), completion("Firewood", household: cabin)]
        }

        await store.deleteHouseholdDirectory(home)

        let state = try decoded(local.appendingPathComponent("device_state.json"), as: DeviceState.self)
        XCTAssertEqual(state.deferredCompletions?.map(\.taskName), ["Firewood"])
    }

    /// Makes `device_state.json` refuse writes while it stays readable.
    private func setDeviceStateLocked(_ locked: Bool, in local: URL) throws {
        let url = local.appendingPathComponent("device_state.json")
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: url)
        }
        try FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: url.path)
    }

    func testAFailedDeviceStateWriteIsRetried() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        try setDeviceStateLocked(true, in: local)
        defer { try? setDeviceStateLocked(false, in: local) }
        await edit(store, mirrors: mirrors) { $0.append(completion("Dishes", household: home)) }
        // A reload reads it back from the global file.
        await edit(store, mirrors: mirrors) { _ in }

        try setDeviceStateLocked(false, in: local)
        await edit(store, mirrors: mirrors) { _ in }
        try download()

        let loaded = await names(TaskStore(directory: local, cloudDirectory: cloud), mirrors: mirrors)
        XCTAssertEqual(loaded, ["Dishes", "Older"])
    }

    func testAnUndoSurvivesAFailedDeviceStateWrite() async throws {
        let (local, cloud) = try roots()
        let mirrors: [UUID: TaskMirror] = [home: .all]
        let download = try pendingDownload(of: [completion("Older", household: home)], in: cloud)
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        await edit(store, mirrors: mirrors) { $0.append(completion("Dishes", household: home)) }
        try download()
        try setDeviceStateLocked(true, in: local)
        defer { try? setDeviceStateLocked(false, in: local) }

        var completions = await store.loadCompletions(mirrors: mirrors)
        completions.removeAll { $0.taskName == "Dishes" }
        let saved = await store.saveCompletions(completions, mirrors: mirrors)
        XCTAssertFalse(saved, "The stale entry is still on disk")
        var loaded = await names(store, mirrors: mirrors)
        XCTAssertEqual(loaded, ["Older"])

        try setDeviceStateLocked(false, in: local)
        await edit(store, mirrors: mirrors) { _ in }
        loaded = await names(TaskStore(directory: local, cloudDirectory: cloud), mirrors: mirrors)
        XCTAssertEqual(loaded, ["Older"])
    }

    // MARK: - Removing a household (#205)

    /// An app on isolated files, with a CloudKit client that is offline once
    /// each joined household's zone has been cached.
    private struct Fixture {
        let app: DataStore
        let local: URL
        let cloud: URL
        let zones: URL
        let sync: CloudKitSync
    }

    @MainActor
    private func fixture() async throws -> Fixture {
        let (local, cloud) = try roots()
        let zones = try temporaryDirectory()
        let sync = CloudKitSync(owned: FakeRecordDatabase(), joined: FakeRecordDatabase(), zoneCacheDirectory: zones)
        sync.isAvailable = false
        let app = DataStore.isolated(store: TaskStore(directory: local, cloudDirectory: cloud), ckSync: sync)
        await app.createHousehold(name: "Home")
        return Fixture(app: app, local: local, cloud: cloud, zones: zones, sync: sync)
    }

    /// Adds a joined household with a cached zone, and makes it active.
    @MainActor
    private func join(_ fixture: Fixture) async throws -> Household {
        let joined = Household.newJoined(name: "Friends", members: [], zoneName: "zone", ownerUserRecordName: "_owner")
        fixture.app.editHouseholdIndex {
            $0.households.append(joined)
            $0.activeHouseholdId = joined.id
        }
        fixture.sync.isAvailable = true
        _ = try await fixture.sync.pullAllRequired(for: joined)
        fixture.sync.isAvailable = false
        XCTAssertEqual(try cachedZones(fixture), 1)
        return joined
    }

    private func cachedZones(_ fixture: Fixture) throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: fixture.zones.path).count
    }

    /// Gives `removed` two members' history, plus records that must survive,
    /// runs `remove`, then saves again and checks what is left.
    @MainActor
    private func assertRemoval(
        of removed: UUID, keeping other: UUID, in fixture: Fixture,
        remove: () async throws -> Void, line: UInt = #line
    ) async throws {
        let app = fixture.app
        let mine = TestFixtures.completion(profileId: app.profile.id, householdId: removed)
        let theirs = TestFixtures.completion(taskName: "Theirs", profileId: UUID(), householdId: removed)
        let kept = completion("Elsewhere", household: other)
        let orphan = completion("Legacy", household: nil)
        app.completions = [mine, theirs, kept, orphan]
        await app.renameActiveProfile(to: "Before")
        // Switching away and back drops nothing.
        let active = app.activeHouseholdId
        for household in app.listHouseholds() { await app.switchHousehold(to: household.id) }
        await app.switchHousehold(to: active)
        XCTAssertEqual(app.completions.count, 4, line: line)

        try await remove()

        let survivors: Set<UUID> = [kept.id, orphan.id]
        XCTAssertEqual(Set(app.completions.map(\.id)), survivors, line: line)
        let removedIDs: Set<UUID> = [mine.id, theirs.id]
        func assertGlobalFilesPurged() throws {
            for root in [fixture.local, fixture.cloud] {
                let global = try decoded(root.appendingPathComponent("completions.json"))
                XCTAssertTrue(removedIDs.isDisjoint(with: global.map(\.id)), line: line)
                XCTAssertTrue(global.contains { $0.id == orphan.id }, line: line)
            }
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.local.appendingPathComponent("households/\(removed.uuidString)").path), line: line)
        }
        // Already gone on disk, and a later save doesn't bring it back.
        try assertGlobalFilesPurged()
        await app.renameActiveProfile(to: "After")
        try assertGlobalFilesPurged()
        let reloaded = await TaskStore(directory: fixture.local, cloudDirectory: fixture.cloud)
            .loadCompletions(mirrors: app.householdIndex.taskMirrors)
        XCTAssertEqual(Set(reloaded.map(\.id)), survivors, line: line)
    }

    @MainActor
    func testDeletingTheActiveHouseholdPurgesItsHistory() async throws {
        let fixture = try await fixture()
        let other = fixture.app.activeHouseholdId
        await fixture.app.createHousehold(name: "Cabin")
        let removed = fixture.app.activeHouseholdId
        try await assertRemoval(of: removed, keeping: other, in: fixture) {
            try await fixture.app.deleteHousehold(removed)
        }
    }

    @MainActor
    func testDeletingAnInactiveHouseholdPurgesItsHistory() async throws {
        let fixture = try await fixture()
        let removed = fixture.app.activeHouseholdId
        await fixture.app.createHousehold(name: "Cabin")
        let other = fixture.app.activeHouseholdId
        try await assertRemoval(of: removed, keeping: other, in: fixture) {
            try await fixture.app.deleteHousehold(removed)
        }
    }

    @MainActor
    func testDeletingTheLastHouseholdPurgesItsHistory() async throws {
        let fixture = try await fixture()
        let removed = fixture.app.activeHouseholdId
        // History of a household this device no longer lists is not touched.
        try await assertRemoval(of: removed, keeping: UUID(), in: fixture) {
            try await fixture.app.deleteHousehold(removed)
        }
    }

    @MainActor
    func testRemovingALostAccessHouseholdPurgesItsHistoryAndZoneCache() async throws {
        let fixture = try await fixture()
        let other = fixture.app.activeHouseholdId
        let joined = try await join(fixture)
        fixture.app.lostAccessHouseholdIDs = [joined.id]
        try await assertRemoval(of: joined.id, keeping: other, in: fixture) {
            try await fixture.app.deleteHousehold(joined.id)
        }
        XCTAssertEqual(try cachedZones(fixture), 0)
        XCTAssertTrue(fixture.app.lostAccessHouseholdIDs.isEmpty)
    }

    @MainActor
    func testLeavingAJoinedHouseholdOfflinePurgesItsHistoryAndZoneCache() async throws {
        let fixture = try await fixture()
        let other = fixture.app.activeHouseholdId
        let joined = try await join(fixture)
        try await assertRemoval(of: joined.id, keeping: other, in: fixture) {
            await fixture.app.leaveJoinedHouseholdForOnboarding()
        }
        XCTAssertEqual(try cachedZones(fixture), 0)
    }

    /// The delete dialog promises that XP, level and streak are unaffected.
    @MainActor
    func testRemovingAHouseholdKeepsTheStreakButNotItsHistory() async throws {
        let fixture = try await fixture()
        let app = fixture.app
        let removed = app.activeHouseholdId
        app.completions = (0..<3).flatMap { daysAgo in
            (0..<2).map { _ in
                TestFixtures.completion(
                    at: Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!,
                    profileId: app.profile.id, householdId: removed
                )
            }
        }
        app.refreshStreakState()
        XCTAssertEqual(app.profile.currentStreak, 3)

        try await app.deleteHousehold(removed)
        await app.load()

        XCTAssertTrue(app.completions.isEmpty)
        XCTAssertEqual(app.profile.currentStreak, 3)
        XCTAssertEqual(app.profile.longestStreak, 3)
        XCTAssertEqual(app.profile.retainedActiveDays.count, 3)

        // The next completion continues it rather than starting over.
        await app.addCustomTask(HouseholdTask(
            id: UUID(), name: "Dishes", description: "", frequency: .daily,
            estimatedMinutes: 5, difficulty: .easy, supplies: [], isActive: true
        ))
        let task = try XCTUnwrap(app.tasks.first)
        await app.completeTask(task)
        XCTAssertEqual(app.profile.currentStreak, 3)
    }

    /// An older build on another device can leave a household's records in the
    /// global file, where they are ignored while it has its own file.
    @MainActor
    func testRemovingAHouseholdRewritesAStaleGlobalCopy() async throws {
        let fixture = try await fixture()
        let removed = fixture.app.activeHouseholdId
        await fixture.app.createHousehold(name: "Cabin")
        let mirrors = fixture.app.householdIndex.taskMirrors
        let store = TaskStore(directory: fixture.local, cloudDirectory: fixture.cloud)
        await store.saveCompletions([completion("Stale", household: removed)], mirrors: [:])

        try await fixture.app.deleteHousehold(removed)

        let reloaded = await store.loadCompletions(mirrors: mirrors.filter { $0.key != removed })
        XCTAssertTrue(reloaded.isEmpty)
    }

    // MARK: - Every copy of a removed household

    private func exists(_ path: String, in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
    }

    /// The history kept when the global file was split, and a set-aside
    /// bootstrap's, are never loaded or saved again.
    @MainActor
    func testRemovingAHouseholdErasesItFromTheKeptCopiesOfTheGlobalFile() async throws {
        let fixture = try await fixture()
        let removed = fixture.app.activeHouseholdId
        await fixture.app.createHousehold(name: "Cabin")
        let gone = completion("Theirs", household: removed)
        let kept = completion("Elsewhere", household: fixture.app.activeHouseholdId)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let copies = ["completions.json.pre-split", "completions.json.bootstrap-1"]
            .map { fixture.local.appendingPathComponent($0) }
        for copy in copies { try encoder.encode([gone, kept]).write(to: copy) }

        try await fixture.app.deleteHousehold(removed)

        for copy in copies { XCTAssertEqual(try decoded(copy).map(\.id), [kept.id], copy.lastPathComponent) }
    }

    /// Migration leaves the flat files in place, housemates' names included.
    @MainActor
    func testRemovingTheMigratedHouseholdDeletesTheFlatFilesItCameFrom() async throws {
        let (local, cloud) = try roots()
        let flatFiles = ["tasks.json", "supply_stock.json", "household.json"]
        for root in [local, cloud] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("[]".utf8).write(to: root.appendingPathComponent("tasks.json"))
            try Data(#"{"Soap":"Low"}"#.utf8).write(to: root.appendingPathComponent("supply_stock.json"))
            try Data(#"[{"id":"\#(UUID().uuidString)","name":"Housemate"}]"#.utf8)
                .write(to: root.appendingPathComponent("household.json"))
        }
        let sync = CloudKitSync(owned: FakeRecordDatabase(), joined: FakeRecordDatabase(), zoneCacheDirectory: nil)
        sync.isAvailable = false
        let macLocal = try temporaryDirectory()
        for file in flatFiles {
            try FileManager.default.copyItem(at: local.appendingPathComponent(file), to: macLocal.appendingPathComponent(file))
        }
        let app = DataStore(store: TaskStore(directory: local, cloudDirectory: cloud), defaults: try freshPreferences(),
                            widgetDefaults: nil, ckSync: sync)
        await app.load()
        // The user's other device adopts the migrated household, which is
        // mirrored once the first iCloud scan finds no other index.
        await app.store.finishCloudReconciliationIfRemoteEmpty()
        let mac = DataStore(store: TaskStore(directory: macLocal, cloudDirectory: cloud), defaults: try freshPreferences(),
                            widgetDefaults: nil, ckSync: sync)
        await mac.load()
        XCTAssertEqual(mac.activeHouseholdId, app.activeHouseholdId)
        XCTAssertEqual(app.supplyStock, ["Soap": .low], "Migrated")
        let migrated = app.activeHouseholdId

        await app.createHousehold(name: "Cabin")
        let cabin = app.activeHouseholdId
        try await app.deleteHousehold(cabin)
        for file in flatFiles { XCTAssertTrue(exists(file, in: local), "Another household's removal keeps \(file)") }

        try await app.deleteHousehold(migrated)
        await mac.load()
        for root in [local, cloud, macLocal] {
            for file in flatFiles { XCTAssertFalse(exists(file, in: root), "\(root.lastPathComponent)/\(file)") }
        }
    }

    @MainActor
    func testAColdLaunchDeletesAnAdoptingDevicesFlatFiles() async throws {
        let (local, cloud) = try roots()
        let phoneStore = TaskStore(directory: local, cloudDirectory: cloud)
        let migrated = Household.newLocal(name: "Home", members: [], zoneName: ZoneName.household)
        await phoneStore.saveHouseholdIndex(HouseholdIndex(
            households: [migrated], activeHouseholdId: migrated.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        ))
        let macLocal = try temporaryDirectory()
        try Data("[]".utf8).write(to: macLocal.appendingPathComponent("household.json"))
        let preferences = try freshPreferences()
        func launchMac() async {
            await DataStore(store: TaskStore(directory: macLocal, cloudDirectory: cloud), defaults: preferences,
                            widgetDefaults: nil).load()
        }
        await launchMac()
        XCTAssertTrue(exists("household.json", in: macLocal))

        let phone = DataStore.isolated(store: phoneStore)
        await phone.load()
        try await phone.deleteHousehold(migrated.id)
        await launchMac()

        XCTAssertFalse(exists("household.json", in: macLocal))
    }

    /// The same person's second device, sharing `first`'s iCloud folder.
    @MainActor
    private func secondDevice(of first: Fixture) async throws -> Fixture {
        let local = try temporaryDirectory()
        let zones = try temporaryDirectory()
        let sync = CloudKitSync(owned: FakeRecordDatabase(), joined: FakeRecordDatabase(), zoneCacheDirectory: zones)
        sync.isAvailable = false
        let app = DataStore.isolated(store: TaskStore(directory: local, cloudDirectory: first.cloud), ckSync: sync)
        await app.load()
        return Fixture(app: app, local: local, cloud: first.cloud, zones: zones, sync: sync)
    }

    /// Opens every household once, so each has files on this device.
    @MainActor
    private func openEveryHousehold(on device: Fixture) async {
        for household in device.app.listHouseholds() {
            await device.app.switchHousehold(to: household.id)
            await device.app.addCustomTask(HouseholdTask(
                id: UUID(), name: "Dishes", description: "", frequency: .daily,
                estimatedMinutes: 5, difficulty: .easy, supplies: [], isActive: true
            ))
        }
    }

    @MainActor
    func testAHouseholdRemovedOnOneDeviceIsErasedFromTheOthers() async throws {
        let phone = try await fixture()
        let kept = phone.app.activeHouseholdId
        let joined = try await join(phone)
        await phone.app.renameActiveProfile(to: "Me")
        let mac = try await secondDevice(of: phone)
        await openEveryHousehold(on: mac)
        mac.sync.isAvailable = true
        for household in mac.app.listHouseholds() { _ = try await mac.sync.pullAllRequired(for: household) }
        mac.sync.isAvailable = false
        XCTAssertTrue(exists("households/\(joined.id.uuidString)", in: mac.local))
        XCTAssertEqual(try cachedZones(mac), 2)

        await phone.app.load()
        await phone.app.switchHousehold(to: joined.id)
        await phone.app.leaveJoinedHouseholdForOnboarding()
        // A cold launch: nothing in memory names the household any more.
        let relaunched = DataStore.isolated(
            store: TaskStore(directory: mac.local, cloudDirectory: mac.cloud), ckSync: mac.sync
        )
        await relaunched.load()

        XCTAssertFalse(relaunched.listHouseholds().contains { $0.id == joined.id })
        XCTAssertFalse(exists("households/\(joined.id.uuidString)", in: mac.local))
        XCTAssertEqual(try cachedZones(mac), 1, "The other household keeps its cached zone")
        XCTAssertTrue(exists("households/\(kept.uuidString)", in: mac.local))
    }

    @MainActor
    func testResettingOneDeviceErasesTheHouseholdsFromTheOthers() async throws {
        let phone = try await fixture()
        let home = phone.app.activeHouseholdId
        await phone.app.renameActiveProfile(to: "Me")
        let mac = try await secondDevice(of: phone)
        await openEveryHousehold(on: mac)

        await phone.app.load()
        try await phone.app.resetAll()
        await mac.app.load()

        XCTAssertFalse(exists("households/\(home.uuidString)", in: mac.local))
    }

    /// A device can hold a removed household's history in a kept copy without
    /// ever having written a folder for it.
    @MainActor
    func testAKeptCopyIsErasedEvenWhenTheHouseholdHasNoFolder() async throws {
        let (local, cloud) = try roots()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        var index = TestFixtures.householdIndex(named: "Home")
        index.removeHousehold(home)
        await store.saveHouseholdIndex(index)
        let kept = completion("Elsewhere", household: index.activeHouseholdId)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let copy = local.appendingPathComponent("completions.json.pre-split")
        try encoder.encode([completion("Theirs", household: home), kept]).write(to: copy)

        await DataStore.isolated(store: store).load()

        XCTAssertEqual(try decoded(copy).map(\.id), [kept.id])
    }

    @MainActor
    func testAFailedErasureIsRetriedOnTheNextLoad() async throws {
        let (local, cloud) = try roots()
        let store = TaskStore(directory: local, cloudDirectory: cloud)
        var index = TestFixtures.householdIndex(named: "Home")
        index.removeHousehold(home)
        await store.saveHouseholdIndex(index)
        let parent = local.appendingPathComponent("households")
        try FileManager.default.createDirectory(at: householdFile("", in: local), withIntermediateDirectories: true)
        func setPermissions(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: parent.path)
        }
        try setPermissions(0o500)
        let app = DataStore.isolated(store: store)
        await app.load()
        XCTAssertTrue(exists("households/\(home.uuidString)", in: local))

        try setPermissions(0o700)
        await app.load()

        XCTAssertFalse(exists("households/\(home.uuidString)", in: local))
    }

    /// An older build on another device can write a removed household's
    /// history back into the global file, which every load reads.
    @MainActor
    func testARemovedHouseholdsHistoryWrittenBackByAnotherDeviceIsErased() async throws {
        let fixture = try await fixture()
        let removed = fixture.app.activeHouseholdId
        let me = fixture.app.profile.id
        try await fixture.app.deleteHousehold(removed)
        let mine = TestFixtures.completion(profileId: me, householdId: removed)
        let theirs = completion("Theirs", household: removed)
        let orphan = completion("Legacy", household: UUID())
        let store = TaskStore(directory: fixture.local, cloudDirectory: fixture.cloud)
        await store.saveCompletions([mine, theirs, orphan], mirrors: [:])

        let app = DataStore.isolated(store: store, ckSync: fixture.sync)
        await app.load()

        XCTAssertEqual(app.completions.map(\.id), [orphan.id])
        XCTAssertEqual(app.profile.currentStreak, 1, "The user's own days still count")
        for root in [fixture.local, fixture.cloud] {
            XCTAssertEqual(try decoded(root.appendingPathComponent("completions.json")).map(\.id), [orphan.id])
        }
    }

    /// An index can also lose a household by being replaced (#99); its files
    /// are then the only way to recover it.
    @MainActor
    func testAHouseholdMissingFromAReplacedIndexKeepsItsFiles() async throws {
        let phone = try await fixture()
        let home = phone.app.activeHouseholdId
        await openEveryHousehold(on: phone)

        await TaskStore(directory: phone.local, cloudDirectory: phone.cloud)
            .saveHouseholdIndex(TestFixtures.householdIndex(named: "Replacement"))
        await phone.app.load()

        XCTAssertFalse(phone.app.listHouseholds().contains { $0.id == home })
        // Removing another household doesn't take the missing one's files.
        try Data("[]".utf8).write(to: phone.local.appendingPathComponent("household.json"))
        await phone.app.createHousehold(name: "Cabin")
        try await phone.app.deleteHousehold(phone.app.activeHouseholdId)
        await phone.app.load()
        XCTAssertTrue(exists("households/\(home.uuidString)", in: phone.local))
        XCTAssertTrue(exists("household.json", in: phone.local))
    }
}
