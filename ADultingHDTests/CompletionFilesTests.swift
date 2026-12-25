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

    private func decoded(_ url: URL) throws -> [TaskCompletion] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([TaskCompletion].self, from: Data(contentsOf: url))
    }

    private func householdFile(_ name: String, in root: URL) -> URL {
        root.appendingPathComponent("households/\(home.uuidString)/\(name)")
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
}
