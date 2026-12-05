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
        let personal = completion("Journal", task: journal, household: home)

        await store.saveCompletions([shared, personal], mirrors: [home: .privateOnly([journal])])

        XCTAssertEqual(try decoded(householdFile("private_completions.json", in: cloud)).map(\.id), [personal.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: householdFile("completions.json", in: cloud).path))
        let loaded = await store.loadCompletions(mirrors: [home: .privateOnly([journal])])
        XCTAssertEqual(Set(loaded.map(\.id)), [shared.id, personal.id])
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
}
