import CloudKit
import os
import XCTest
@testable import ADultingHD

/// Holds the first disk operation it sees after `hold()` until `release()`,
/// and notes which thread every disk operation ran on.
private final class DiskGate: Sendable {
    private let armed = OSAllocatedUnfairLock(initialState: false)
    private let threads = OSAllocatedUnfairLock(initialState: [Bool]())
    /// Fulfilled when the held operation starts.
    let arrived = XCTestExpectation(description: "disk work started")
    private let releasing = AsyncStream.makeStream(of: Void.self)

    var onMainThread: [Bool] { threads.withLock { $0 } }

    func hold() { armed.withLock { $0 = true } }
    func release() { releasing.continuation.yield() }

    var hook: @Sendable (Bool) async -> Void {
        { [self] isMain in
            threads.withLock { $0.append(isMain) }
            let holds = armed.withLock { armed in
                defer { armed = false }
                return armed
            }
            guard holds else { return }
            arrived.fulfill()
            for await _ in releasing.stream { break }
        }
    }
}

/// The zone cache reads and writes off the main actor, so removals and other
/// saves can arrive while it does.
@MainActor
final class CloudKitZoneCacheTests: XCTestCase {
    private let key = "owner|zone-a"
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private var removals: [(name: String, run: (CloudKitZoneCache) -> Void)] {
        let key = key
        return [
            ("remove", { $0.remove(key) }),
            ("removeAll", { $0.removeAll() }),
            ("removeAll(except:)", { $0.removeAll(except: []) }),
        ]
    }

    private func save(token: String, in cache: CloudKitZoneCache, for key: String) async {
        var zone = await cache.zone(key)
        zone.token = Data(token.utf8)
        await cache.store(zone, for: key)
    }

    /// The token a relaunched app would read.
    private func savedToken() async -> String? {
        let zone = await CloudKitZoneCache(directory: directory).zone(key)
        return zone.token.map { String(decoding: $0, as: UTF8.self) }
    }

    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    func testRemovingAZoneWhileItIsSavedBringsNothingBack() async throws {
        for removal in removals {
            let gate = DiskGate()
            let cache = CloudKitZoneCache(directory: directory, diskWorkHook: gate.hook)
            var zone = await cache.zone(key)
            zone.token = Data("token".utf8)

            gate.hold()
            let saving = Task { [zone] in await cache.store(zone, for: key) }
            await fulfillment(of: [gate.arrived], timeout: 5)
            removal.run(cache)
            // Nothing a relaunch would read, even before the save finishes.
            XCTAssertEqual(try files().filter { $0.hasSuffix(".plist") }, [], removal.name)
            gate.release()
            await saving.value

            XCTAssertEqual(try files(), [], removal.name)
            let after = await cache.zone(key)
            XCTAssertNil(after.token, removal.name)
        }
    }

    func testRemovingAZoneWhileItIsReadBringsNothingBack() async throws {
        for removal in removals {
            await save(token: "token", in: CloudKitZoneCache(directory: directory), for: key)
            let gate = DiskGate()
            let cache = CloudKitZoneCache(directory: directory, diskWorkHook: gate.hook)

            gate.hold()
            let loading = Task { await cache.zone(key) }
            await fulfillment(of: [gate.arrived], timeout: 5)
            removal.run(cache)
            gate.release()
            var loaded = await loading.value

            XCTAssertNil(loaded.token, removal.name)
            // The caller goes on to fetch and save; that save is dropped too.
            loaded.token = Data("fetched".utf8)
            await cache.store(loaded, for: key)
            XCTAssertEqual(try files(), [], removal.name)
            let after = await cache.zone(key)
            XCTAssertNil(after.token, removal.name)
        }
    }

    func testACopyStoredWhileTheZoneIsReadWins() async throws {
        await save(token: "on disk", in: CloudKitZoneCache(directory: directory), for: key)
        let gate = DiskGate()
        let cache = CloudKitZoneCache(directory: directory, diskWorkHook: gate.hook)

        gate.hold()
        let first = Task { await cache.zone(key) }
        await fulfillment(of: [gate.arrived], timeout: 5)
        await save(token: "newer", in: cache, for: key)
        gate.release()
        let read = await first.value

        XCTAssertEqual(read.token, Data("newer".utf8))
        let after = await cache.zone(key)
        XCTAssertEqual(after.token, Data("newer".utf8))
    }

    func testAnOlderSaveDoesNotLandAfterANewerOne() async throws {
        let gate = DiskGate()
        let cache = CloudKitZoneCache(directory: directory, diskWorkHook: gate.hook)
        var zone = await cache.zone(key)
        zone.token = Data("older".utf8)

        gate.hold()
        let older = Task { [zone] in await cache.store(zone, for: key) }
        await fulfillment(of: [gate.arrived], timeout: 5)
        let newer = Task { await save(token: "newer", in: cache, for: key) }
        // Another zone's whole save fits in meanwhile.
        await save(token: "other", in: cache, for: "owner|zone-b")
        gate.release()
        await older.value
        await newer.value

        let token = await savedToken()
        XCTAssertEqual(token, "newer")
        XCTAssertEqual(try files().count, 2, "The older save's staged file is discarded")
    }

    func testARemovedZonesSaveDoesNotTakeTheNextOnesFileWithIt() async throws {
        let gate = DiskGate()
        let cache = CloudKitZoneCache(directory: directory, diskWorkHook: gate.hook)
        var zone = await cache.zone(key)
        zone.token = Data("removed".utf8)

        gate.hold()
        let stale = Task { [zone] in await cache.store(zone, for: key) }
        await fulfillment(of: [gate.arrived], timeout: 5)
        cache.remove(key)
        let recreated = Task { await save(token: "recreated", in: cache, for: key) }
        await save(token: "other", in: cache, for: "owner|zone-b")
        gate.release()
        await stale.value
        await recreated.value

        let token = await savedToken()
        XCTAssertEqual(token, "recreated")
    }

    func testDiskWorkStaysOffTheMainActor() async throws {
        let gate = DiskGate()
        let cache = CloudKitZoneCache(directory: directory, diskWorkHook: gate.hook)

        await save(token: "token", in: cache, for: key)

        // One read (there was no file yet) and one write.
        XCTAssertEqual(gate.onMainThread, [false, false])
    }

    func testPulledRecordsAreDecodedOffTheMainActor() async throws {
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        let database = FakeRecordDatabase()
        let sync = CloudKitSync(owned: database, joined: FakeRecordDatabase()) { _ in
            threads.withLock { $0.append(pthread_main_np() != 0) }
            return (nil, nil)
        }
        let household = Household.newLocal(name: "Home", members: [])
        let completion = TestFixtures.completion()
        database.stored[RecordType.completion] = [
            completion.toCKRecord(zoneID: CKRecordZone.ID(zoneName: household.zoneName)),
        ]

        let payload = try await sync.pullAllRequired(for: household)

        XCTAssertEqual(payload.completions.map(\.id), [completion.id])
        XCTAssertEqual(threads.withLock { $0 }, [false])
    }
}
