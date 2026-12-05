import XCTest
@testable import ADultingHD

/// The pull merge on its own, without a `DataStore`.
final class CloudMergeTests: XCTestCase {
    private let household = UUID()

    private func task(_ name: String, personal: Bool = false) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
        task.isPersonal = personal
        return task
    }

    private func local(
        tasks: [HouseholdTask] = [],
        completions: [TaskCompletion] = [],
        supplyStock: [String: SupplyStock] = [:],
        pendingDeletions: Set<UUID> = [],
        seen: Set<UUID> = []
    ) -> CloudMerge.Local {
        CloudMerge.Local(
            tasks: tasks, completions: completions, supplyStock: supplyStock,
            persistedPrivateTaskIDs: [], releasedPersonalTaskIDs: [],
            pendingDeletions: pendingDeletions, seenRecordIDs: seen
        )
    }

    private func payload(
        tasks: [HouseholdTask] = [],
        completions: [TaskCompletion] = [],
        personalTaskIDs: Set<UUID> = [],
        recordIDs: Set<UUID>? = nil,
        supplyStock: [String: SupplyStock] = [:]
    ) -> CloudKitPayload {
        CloudKitPayload(
            tasks: tasks, completions: completions, profiles: [], inviterName: nil,
            personalTaskIDs: personalTaskIDs, recordIDs: recordIDs, supplyStock: supplyStock
        )
    }

    func testSharedTasksArriveAndPersonalOnesStayLocal() {
        let mine = task("Journal", personal: true)
        let shared = task("Dishes")
        let staleCopy = task("Diary")

        let result = CloudMerge.apply(
            payload(tasks: [shared], personalTaskIDs: [staleCopy.id]),
            to: local(tasks: [mine, staleCopy]),
            householdID: household
        )

        XCTAssertEqual(Set(result.tasks.map(\.id)), [mine.id, shared.id], "A personal marker removes a stale shared copy")
        XCTAssertEqual(result.cloudTaskIDs, [shared.id])
        XCTAssertEqual(result.localPersonalTaskIDs, [mine.id])
        XCTAssertEqual(result.cloudPersonalTaskIDs, [staleCopy.id])
    }

    func testNewCompletionsJoinTheHouseholdOnceAndPendingDeletionsStayGone() {
        let dishes = task("Dishes")
        let known = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 1))
        let fresh = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 3))
        let undone = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 2))

        let result = CloudMerge.apply(
            payload(tasks: [dishes], completions: [known, fresh, undone]),
            to: local(tasks: [dishes], completions: [known], pendingDeletions: [undone.id]),
            householdID: household
        )

        XCTAssertEqual(result.completions.map(\.id), [fresh.id, known.id], "Newest first, no duplicate, no undone one")
        XCTAssertEqual(result.completions.first?.householdId, household)
        XCTAssertEqual(result.tasks.first?.lastCompleted, fresh.completedAt)
    }

    func testRecordsSomeoneElseDeletedLeaveThisDevice() {
        let kept = task("Dishes")
        let deleted = task("Laundry")
        let undone = TestFixtures.completion(taskId: kept.id)

        let result = CloudMerge.apply(
            payload(tasks: [kept], recordIDs: [kept.id]),
            to: local(tasks: [kept, deleted], completions: [undone], seen: [kept.id, deleted.id, undone.id]),
            householdID: household
        )

        XCTAssertEqual(result.tasks.map(\.id), [kept.id])
        XCTAssertTrue(result.completions.isEmpty)
        XCTAssertEqual(result.remotelyDeleted, [deleted.id, undone.id])
        XCTAssertEqual(result.removedTasks.map(\.id), [deleted.id])
    }

    func testSupplyLevelsChangeOnlyWhenTheZoneDiffers() {
        let unchanged = CloudMerge.apply(
            payload(supplyStock: ["Soap": .low]),
            to: local(supplyStock: ["Soap": .low, "Sponges": .out]),
            householdID: household
        )
        XCTAssertNil(unchanged.supplyStock)

        let changed = CloudMerge.apply(
            payload(supplyStock: ["Soap": .out]),
            to: local(supplyStock: ["Soap": .low, "Sponges": .out]),
            householdID: household
        )
        XCTAssertEqual(changed.supplyStock, ["Soap": .out, "Sponges": .out])
    }
}
