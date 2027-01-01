import CloudKit
import os
import XCTest
@testable import ADultingHD

/// The zone cache works off the main actor, so a removal can arrive while a
/// zone is read, fetched or saved.
@MainActor
final class CloudKitZoneCacheTests: XCTestCase {
    private let key = "owner|zone-a"

    private let removals: [(name: String, run: @Sendable (CloudKitZoneCache) async -> Void)] = [
        ("remove", { await $0.remove("owner|zone-a") }),
        ("removeAll", { await $0.removeAll() }),
        ("removeAll(except:)", { await $0.removeAll(except: []) }),
    ]

    private func records(_ count: Int) -> CloudKitZoneChanges {
        let zoneID = CKRecordZone.ID(zoneName: "zone-a")
        return CloudKitZoneChanges(
            changed: (0..<count).map { _ in TestFixtures.completion().toCKRecord(zoneID: zoneID) },
            deleted: [], token: Data("token".utf8), moreComing: false
        )
    }

    private func assertGone(_ name: String, from cache: CloudKitZoneCache, in directory: URL) async throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [], name)
        let inMemory = await cache.zone(key)
        XCTAssertNil(inMemory.token, name)
        XCTAssertTrue(inMemory.records.isEmpty, name)
    }

    /// Whichever of the two runs first, nothing of the zone may remain.
    func testRemovingAZoneWhileItIsSavedBringsNothingBack() async throws {
        for removal in removals {
            for removesFirst in [false, true] {
                let directory = try temporaryDirectory()
                let cache = CloudKitZoneCache(directory: directory)
                var zone = await cache.zone(key)
                zone.apply(records(200))

                let save = { @Sendable [key, zone] in await cache.store(zone, for: key) }
                let remove = { @Sendable in await removal.run(cache) }
                let first = Task.detached(operation: removesFirst ? remove : save)
                let second = Task.detached(operation: removesFirst ? save : remove)
                await first.value
                await second.value

                try await assertGone(removal.name, from: cache, in: directory)
            }
        }
    }

    /// A pull reads the zone, fetches, then saves. A removal during the fetch
    /// makes that save void, also when the zone was only on disk before.
    func testASaveFromAFetchThatBeganBeforeARemovalIsDropped() async throws {
        for removal in removals {
            let directory = try temporaryDirectory()
            let earlier = CloudKitZoneCache(directory: directory)
            var saved = await earlier.zone(key)
            saved.apply(records(1))
            await earlier.store(saved, for: key)

            let cache = CloudKitZoneCache(directory: directory)
            var fetching = await cache.zone(key)
            XCTAssertEqual(fetching.records.count, 1, removal.name)
            await removal.run(cache)
            fetching.apply(records(1))
            await cache.store(fetching, for: key)

            try await assertGone(removal.name, from: cache, in: directory)
        }
    }

    func testAZoneFetchedAgainAfterARemovalIsSaved() async throws {
        let directory = try temporaryDirectory()
        let cache = CloudKitZoneCache(directory: directory)
        await cache.remove(key)
        var zone = await cache.zone(key)
        zone.apply(records(2))
        await cache.store(zone, for: key)

        let relaunched = await CloudKitZoneCache(directory: directory).zone(key)
        XCTAssertEqual(relaunched.token, Data("token".utf8))
        XCTAssertEqual(Set(relaunched.records.keys), Set(zone.records.keys))
    }

    /// The bare property list earlier builds wrote, with the same shape.
    private struct UncompressedStored: Encodable {
        var token: Data
        var records: [Data]
    }

    private func archived(_ count: Int) throws -> [Data] {
        try records(count).changed.map { try NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
    }

    private func uncompressedPlist(records: [Data]) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(UncompressedStored(token: Data("token".utf8), records: records))
    }

    private func cacheFile(in directory: URL) throws -> URL {
        try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
    }

    /// Saves one record so the zone's cache file exists, and returns that file.
    private func seedCache(in directory: URL) async throws -> URL {
        let cache = CloudKitZoneCache(directory: directory)
        var zone = await cache.zone(key)
        zone.apply(records(1))
        await cache.store(zone, for: key)
        return try cacheFile(in: directory)
    }

    func testASavedCacheIsCompressedAndRoundTrips() async throws {
        let directory = try temporaryDirectory()
        let cache = CloudKitZoneCache(directory: directory)
        var zone = await cache.zone(key)
        zone.apply(records(200))
        await cache.store(zone, for: key)

        let file = try Data(contentsOf: try cacheFile(in: directory))
        XCTAssertFalse(file.starts(with: Data("bplist".utf8)))
        let uncompressed = try uncompressedPlist(records: try archived(200))
        XCTAssertLessThan(file.count, uncompressed.count / 2)

        let relaunched = await CloudKitZoneCache(directory: directory).zone(key)
        XCTAssertEqual(relaunched.token, Data("token".utf8))
        XCTAssertEqual(relaunched.records.count, 200)
        XCTAssertEqual(Set(relaunched.records.keys), Set(zone.records.keys))
    }

    /// Earlier builds wrote the file uncompressed. Its token must still be
    /// reused, so the pull after an update is not a full fetch.
    func testAnUncompressedCacheFromAnEarlierBuildKeepsItsToken() async throws {
        let directory = try temporaryDirectory()
        let file = try await seedCache(in: directory)
        try uncompressedPlist(records: try archived(3)).write(to: file)

        let cache = CloudKitZoneCache(directory: directory)
        let loaded = await cache.zone(key)
        XCTAssertEqual(loaded.token, Data("token".utf8))
        XCTAssertEqual(loaded.records.count, 3)

        await cache.store(loaded, for: key)
        XCTAssertFalse(try Data(contentsOf: file).starts(with: Data("bplist".utf8)))
    }

    func testACorruptCacheFallsBackToAFullFetch() async throws {
        let directory = try temporaryDirectory()
        let file = try await seedCache(in: directory)
        try Data("not a cache".utf8).write(to: file)

        let loaded = await CloudKitZoneCache(directory: directory).zone(key)
        XCTAssertNil(loaded.token)
        XCTAssertTrue(loaded.records.isEmpty)
    }

    /// Bytes that decompress cleanly but aren't a cache must also start over.
    func testACompressedCacheThatDoesNotDecodeFallsBackToAFullFetch() async throws {
        let directory = try temporaryDirectory()
        let file = try await seedCache(in: directory)
        try (Data("not a property list".utf8) as NSData).compressed(using: .lzfse).write(to: file)

        let loaded = await CloudKitZoneCache(directory: directory).zone(key)
        XCTAssertNil(loaded.token)
        XCTAssertTrue(loaded.records.isEmpty)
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
