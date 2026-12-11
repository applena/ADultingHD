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
            pendingDeletions: pendingDeletions, seenRecordIDs: seen
        )
    }

    private func payload(
        tasks: [HouseholdTask] = [],
        completions: [TaskCompletion] = [],
        recordIDs: Set<UUID>? = nil,
        supplyStock: [String: SupplyStock] = [:]
    ) -> CloudKitPayload {
        CloudKitPayload(
            tasks: tasks, completions: completions, profiles: [], inviterName: nil,
            recordIDs: recordIDs, supplyStock: supplyStock
        )
    }

    func testSharedTasksArriveAndPersonalOnesStayLocal() {
        let mine = task("Journal", personal: true)
        let shared = task("Dishes")
        // The zone still holds the journal: its deletion hasn't landed.
        var sharedCopy = mine
        sharedCopy.isPersonal = false

        let result = CloudMerge.apply(
            payload(tasks: [shared, sharedCopy]),
            to: local(tasks: [mine]),
            householdID: household
        )

        XCTAssertEqual(Set(result.tasks.map(\.id)), [mine.id, shared.id])
        XCTAssertEqual(result.tasks.first { $0.id == mine.id }?.isPersonal, true, "The local personal copy wins")
        XCTAssertEqual(result.cloudTaskIDs, [shared.id])
    }

    /// A task made personal on another device left the zone. Here it leaves
    /// like any deleted task, with its completions; personal records were
    /// never in the zone, so their absence deletes nothing.
    func testATaskMadePersonalElsewhereLeavesLikeADeletedOne() {
        let journal = task("Journal")
        let dishes = task("Dishes", personal: true)
        let journalDone = TestFixtures.completion(taskId: journal.id, at: TestFixtures.date(2026, 1, 1), householdId: household)
        var privateDone = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 2), householdId: household)
        privateDone.isPersonal = true

        let result = CloudMerge.apply(
            payload(recordIDs: []),
            to: local(tasks: [journal, dishes], completions: [journalDone, privateDone],
                      seen: [journal.id, journalDone.id, dishes.id, privateDone.id]),
            householdID: household
        )

        XCTAssertEqual(result.tasks.map(\.id), [dishes.id])
        XCTAssertEqual(result.completions.map(\.id), [privateDone.id])
        XCTAssertEqual(result.remotelyDeleted, [journal.id, journalDone.id])
        XCTAssertEqual(result.removedTasks.map(\.id), [journal.id])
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

    func testTaskDatesUseThisHouseholdsHistoryWhileKeepingOtherHouseholdsCompletions() {
        var dishes = task("Dishes")
        let prior = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 1), householdId: household)
        let legacy = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 2))
        let otherHome = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 3), householdId: UUID())
        dishes.lastCompleted = legacy.completedAt
        dishes.scheduledOverrideDate = TestFixtures.date(2026, 1, 4)
        var cloudTask = dishes
        cloudTask.lastCompleted = prior.completedAt
        cloudTask.scheduledOverrideDate = nil

        let result = CloudMerge.apply(
            payload(tasks: [cloudTask]),
            to: local(tasks: [dishes], completions: [prior, otherHome, legacy]),
            householdID: household
        )

        XCTAssertEqual(result.tasks.first?.lastCompleted, legacy.completedAt)
        XCTAssertEqual(result.tasks.first?.scheduledOverrideDate, dishes.scheduledOverrideDate)
        XCTAssertEqual(result.completions.map(\.id), [otherHome.id, legacy.id, prior.id])
        XCTAssertEqual(result.completions.first?.householdId, otherHome.householdId)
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
