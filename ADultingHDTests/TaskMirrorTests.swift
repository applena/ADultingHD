import XCTest
@testable import ADultingHD

/// A shared household's tasks reach the user's other devices through CloudKit
/// only; iCloud Documents carries just its private tasks (#110 step 2).
final class TaskMirrorTests: XCTestCase {
    private func makeTask(_ name: String, personal: Bool = false) -> HouseholdTask {
        var task = HouseholdTask(id: UUID(), name: name, description: "", room: nil, frequency: .weekly,
                                 estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true)
        task.isPersonal = personal
        return task
    }

    private func stores() throws -> (TaskStore, local: URL, cloud: URL) {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        return (TaskStore(directory: local, cloudDirectory: cloud), local, cloud)
    }

    private func file(_ name: String, in root: URL, household: UUID) -> URL {
        root.appendingPathComponent("households/\(household.uuidString)/\(name)")
    }

    private func names(_ tasks: [HouseholdTask]) -> Set<String> { Set(tasks.map(\.name)) }

    private func touch(_ url: URL, secondsAgo: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-secondsAgo)],
                                              ofItemAtPath: url.path)
    }

    func testASharedHouseholdMirrorsOnlyItsPrivateTasksUnderTheirOwnName() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        let dishes = makeTask("Dishes")
        let journal = makeTask("Journal", personal: true)
        let marked = makeTask("Gift shopping")

        await store.saveTasks([dishes, journal, marked], for: id, mirror: .privateOnly([marked.id]))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let mirrored = try decoder.decode([HouseholdTask].self,
                                          from: Data(contentsOf: file("private_tasks.json", in: cloud, household: id)))
        XCTAssertEqual(names(mirrored), ["Journal", "Gift shopping"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("private_task_planning.json", in: cloud, household: id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("tasks.json", in: cloud, household: id).path),
                       "The full iCloud copy is not written for a shared household")
        let saved = try decoder.decode([HouseholdTask].self,
                                       from: Data(contentsOf: file("tasks.json", in: local, household: id)))
        XCTAssertEqual(saved.count, 3, "The local copy keeps every task")
    }

    func testAStaleFullICloudCopyCannotBringBackASharedTask() async throws {
        let (store, _, cloud) = try stores()
        let id = UUID()
        let dishes = makeTask("Dishes")
        let deleted = makeTask("Deleted through CloudKit")
        // Before sharing, iCloud held the full list.
        await store.saveTasks([dishes, deleted], for: id, mirror: .all)
        await store.saveTasks([dishes], for: id, mirror: .privateOnly([]))
        try touch(file("tasks.json", in: cloud, household: id), secondsAgo: -60)

        let loaded = await store.loadTasks(for: id, mirror: .privateOnly([]))

        XCTAssertEqual(names(loaded), ["Dishes"])
    }

    func testPrivateTasksFollowTheNewerPrivateCopy() async throws {
        let (device, local, cloud) = try stores()
        let id = UUID()
        let dishes = makeTask("Dishes")
        let journal = makeTask("Journal", personal: true)
        let removedElsewhere = makeTask("Stretch", personal: true)
        await device.saveTasks([dishes, journal, removedElsewhere], for: id, mirror: .privateOnly([]))
        try touch(file("tasks.json", in: local, household: id), secondsAgo: 120)

        // The user's other device adds one private task and deletes another.
        let other = TaskStore(directory: local.deletingLastPathComponent().appendingPathComponent("other"),
                              cloudDirectory: cloud)
        let added = makeTask("Read", personal: true)
        await other.saveTasks([journal, added], for: id, mirror: .privateOnly([]))

        let loaded = await device.loadTasks(for: id, mirror: .privateOnly([]))

        XCTAssertEqual(names(loaded), ["Dishes", "Journal", "Read"])
    }

    func testANewerLocalCopyKeepsItsOwnPrivateTasks() async throws {
        let (store, _, cloud) = try stores()
        let id = UUID()
        let journal = makeTask("Journal", personal: true)
        await store.saveTasks([makeTask("Dishes"), journal], for: id, mirror: .privateOnly([]))
        try touch(file("private_tasks.json", in: cloud, household: id), secondsAgo: 120)

        let loaded = await store.loadTasks(for: id, mirror: .privateOnly([]))

        XCTAssertEqual(names(loaded), ["Dishes", "Journal"])
    }

    func testAnUnsharedLoadNeverTakesThePrivateCopyAsTheWholeList() async throws {
        let (store, local, cloud) = try stores()
        let id = UUID()
        await store.saveTasks([makeTask("Dishes"), makeTask("Journal", personal: true)], for: id,
                              mirror: .privateOnly([]))
        try touch(file("tasks.json", in: local, household: id), secondsAgo: 120)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("private_tasks.json", in: cloud, household: id).path))

        let loaded = await store.loadTasks(for: id, mirror: .all)

        XCTAssertEqual(names(loaded), ["Dishes", "Journal"])
    }

    func testOnlyCloudBackedHouseholdsNarrowTheMirror() {
        var household = Household.newLocal(name: "Home", members: [], zoneName: ZoneName.household)
        XCTAssertEqual(household.taskMirror, .all)
        let personal = UUID()
        household.personalTaskIDs = [personal]
        household.shareRecordName = "share"
        XCTAssertEqual(household.taskMirror, .privateOnly([personal]))
    }
}
