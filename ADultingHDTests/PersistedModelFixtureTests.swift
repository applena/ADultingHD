import XCTest
@testable import ADultingHD

/// Saved data must keep decoding as the models change. `Fixtures/v1` is the
/// on-disk shape as of December 2026; `v2` adds `TaskCompletion.isPersonal`
/// and drops the index's personal-task id sets (#110); `v3` adds
/// `UserProfile.retainedActiveDays` (#205); `v4` adds
/// `HouseholdIndex.removedHouseholdIDs`. Fixtures are
/// append-only: a model change adds a new folder, it never edits an old file.
final class PersistedModelFixtureTests: XCTestCase {
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Fixture files are named `<name>_<version>.json`: the test bundle
    /// flattens folders, so names must be unique across versions.
    private func fixture(_ name: String, version: String = "v1") throws -> Data {
        let url = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "\(name)_\(version)", withExtension: "json"),
            "Missing fixture \(version)/\(name)_\(version).json"
        )
        return try Data(contentsOf: url)
    }

    // MARK: - Frozen fixtures

    func testV1ProfileDecodes() throws {
        let profile = try decoder.decode(UserProfile.self, from: fixture("profile"))
        XCTAssertEqual(profile.name, "Taylor")
        XCTAssertEqual(profile.totalXP, 340)
        XCTAssertEqual(profile.avatarState.equipped(slot: .character), "cat")
    }

    func testV3ProfileDecodes() throws {
        let profile = try decoder.decode(UserProfile.self, from: fixture("profile", version: "v3"))
        XCTAssertEqual(profile.name, "Taylor")
        XCTAssertEqual(profile.retainedActiveDays.count, 2)
    }

    func testV1CompletionsDecode() throws {
        let completions = try decoder.decode([TaskCompletion].self, from: fixture("completions"))
        XCTAssertEqual(completions.first?.totalXP, 19)
        XCTAssertEqual(completions.first?.periodBonuses, ["daily": 25])
        XCTAssertEqual(completions.first?.isPersonal, false)
    }

    func testV2CompletionsDecode() throws {
        let completions = try decoder.decode([TaskCompletion].self, from: fixture("completions", version: "v2"))
        XCTAssertEqual(completions.map(\.isPersonal), [true, false])
        XCTAssertEqual(completions.last?.totalXP, 19)
    }

    func testV2HouseholdIndexDecodes() throws {
        let index = try decoder.decode(HouseholdIndex.self, from: fixture("households", version: "v2"))
        XCTAssertEqual(index.households.first?.name, "Taylor's Home")
        XCTAssertTrue(index.legacyPrivateTaskIDs.isEmpty)
        XCTAssertTrue(index.removedHouseholdIDs.isEmpty)
    }

    func testV4HouseholdIndexDecodes() throws {
        let index = try decoder.decode(HouseholdIndex.self, from: fixture("households", version: "v4"))
        XCTAssertEqual(index.households.count, 1)
        XCTAssertEqual(index.removedHouseholdIDs.map(\.uuidString), ["77777777-7777-7777-7777-777777777777"])
        let saved = try decoder.decode(HouseholdIndex.self, from: {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(index)
        }())
        XCTAssertEqual(saved.removedHouseholdIDs, index.removedHouseholdIDs)
    }

    func testV1TasksDecode() throws {
        let tasks = try decoder.decode([HouseholdTask].self, from: fixture("tasks"))
        XCTAssertEqual(tasks.first?.name, "Wash dishes")
        XCTAssertEqual(tasks.first?.frequency, .weekly)
        XCTAssertEqual(tasks.first?.scheduledWeekdays, [2])
    }

    func testV1HouseholdIndexDecodes() throws {
        let index = try decoder.decode(HouseholdIndex.self, from: fixture("households"))
        XCTAssertEqual(index.households.first?.name, "Taylor's Home")
        XCTAssertEqual(index.households.first?.members.first?.name, "Taylor")
    }

    func testV1SupplyStockDecodes() throws {
        let stock = try decoder.decode([String: SupplyStock].self, from: fixture("supply_stock"))
        XCTAssertEqual(stock["Dish soap"], .low)
    }

    /// Tasks saved before rooms became freeform (#54): a fixed `category`
    /// and a required `frequency`. "General" meant no room.
    func testPre54TasksDecode() throws {
        let tasks = try decoder.decode([HouseholdTask].self, from: fixture("tasks", version: "legacy-pre54"))
        XCTAssertEqual(tasks.map(\.room), ["Bathroom", nil])
        XCTAssertEqual(tasks.map(\.frequency), [.weekly, .daily])
        XCTAssertEqual(tasks.first?.difficulty, .medium)
    }

    /// Builds from before #54 read `category` and a non-empty `frequency`;
    /// new builds keep writing them until those builds have expired.
    func testNewTasksStillWriteTheLegacyFields() throws {
        let task = HouseholdTask(
            id: UUID(), name: "Water plants", description: "", room: "Greenhouse",
            frequency: .unscheduled, estimatedMinutes: 5, difficulty: .easy, supplies: [], isActive: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(task)) as? [String: Any])
        XCTAssertEqual(json["category"] as? String, "General")
        XCTAssertNotNil(json["frequency"] as? String)
    }

    // MARK: - Missing fields fall back to defaults

    /// Removes each key that isn't identity and checks the rest still decodes.
    private func assertDecodesWithoutEachKey<T: Decodable>(
        _ type: T.Type, from data: Data, required: Set<String>,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in object.keys where !required.contains(key) {
            var trimmed = object
            trimmed.removeValue(forKey: key)
            let json = try JSONSerialization.data(withJSONObject: trimmed)
            XCTAssertNoThrow(try decoder.decode(type, from: json), "\(T.self) without \(key)", file: file, line: line)
        }
    }

    func testProfileToleratesAnyMissingField() throws {
        try assertDecodesWithoutEachKey(UserProfile.self, from: fixture("profile", version: "v3"), required: ["id"])
        let minimal = try decoder.decode(UserProfile.self, from: Data(#"{"id":"11111111-1111-1111-1111-111111111111"}"#.utf8))
        XCTAssertEqual(minimal.totalXP, 0)
        XCTAssertTrue(minimal.avatarState.owns("person"))
    }

    func testCompletionToleratesAnyMissingField() throws {
        let completions = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("completions")) as? [[String: Any]])
        let one = try JSONSerialization.data(withJSONObject: completions[0])
        try assertDecodesWithoutEachKey(TaskCompletion.self, from: one, required: ["id", "taskId", "completedAt"])
    }

    func testAvatarStateToleratesMissingFields() throws {
        let state = try decoder.decode(AvatarState.self, from: Data("{}".utf8))
        XCTAssertEqual(state.equipped(slot: .character), "person")
    }

    func testCloudSyncStateToleratesMissingPendingSupplyDeletions() throws {
        let id = UUID()
        let pendingDelete = UUID()
        let legacyJSON = Data(#"{"seenRecordIDs":["\#(id.uuidString)"],"pendingDeletions":["\#(pendingDelete.uuidString)"]}"#.utf8)
        let state = try decoder.decode(CloudSyncState.self, from: legacyJSON)
        XCTAssertEqual(state.seenRecordIDs, [id])
        XCTAssertEqual(state.pendingDeletions, [pendingDelete])
        XCTAssertTrue(state.pendingSupplyDeletions.isEmpty)
        XCTAssertNil(state.baseline)
        XCTAssertFalse(state.pendingFullPush)
        XCTAssertTrue(state.pendingEditTaskIDs.isEmpty)
        XCTAssertTrue(state.pendingEditSupplyNames.isEmpty)
    }

    // MARK: - Stored raw values

    /// These strings are on disk and in CloudKit. Change the label in
    /// `displayName`, never the raw value.
    func testStoredRawValuesNeverChange() {
        XCTAssertEqual(TaskFrequency.allCases.map(\.rawValue), [
            "No Schedule", "Daily", "Twice Weekly", "Weekly", "Biweekly",
            "Monthly", "Quarterly", "Semi-Annually", "Yearly",
        ])
        XCTAssertEqual(SupplyStock.allCases.map(\.rawValue), ["In Stock", "Low", "Out"])
    }
}
