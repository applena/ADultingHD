import XCTest
@testable import ADultingHD

/// The pull merge on its own, without a `DataStore`.
final class CloudMergeTests: XCTestCase {
    private let household = UUID()
    private let currentProfileID = UUID()

    private func task(_ name: String, personal: Bool = false, supplies: [String] = []) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy,
            supplies: supplies, isActive: true
        )
        task.isPersonal = personal
        return task
    }

    private func local(
        tasks: [HouseholdTask] = [],
        completions: [TaskCompletion] = [],
        supplyStock: [String: SupplyStock] = [:],
        pendingDeletions: Set<UUID> = [],
        seen: Set<UUID> = [],
        unsentTaskIDs: Set<UUID> = [],
        unsentSupplyNames: Set<String> = []
    ) -> CloudMerge.Local {
        CloudMerge.Local(
            tasks: tasks, completions: completions, supplyStock: supplyStock,
            pendingDeletions: pendingDeletions, seenRecordIDs: seen,
            unsentTaskIDs: unsentTaskIDs, unsentSupplyNames: unsentSupplyNames
        )
    }

    private func payload(
        tasks: [HouseholdTask] = [],
        completions: [TaskCompletion] = [],
        recordIDs: Set<UUID>? = nil,
        supplyStock: [String: SupplyStock] = [:],
        otherUserCreatedCompletionIDs: Set<UUID> = [],
        otherUserModifiedCompletionIDs: Set<UUID> = [],
        profileCreators: [UUID: String] = [:],
        completionAuthorship: [UUID: CloudKitPayload.RecordAuthorship] = [:]
    ) -> CloudKitPayload {
        CloudKitPayload(
            tasks: tasks, completions: completions, profiles: [], inviterName: nil,
            recordIDs: recordIDs, supplyStock: supplyStock,
            otherUserCreatedCompletionIDs: otherUserCreatedCompletionIDs,
            otherUserModifiedCompletionIDs: otherUserModifiedCompletionIDs,
            profileCreators: profileCreators,
            completionAuthorship: completionAuthorship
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
            householdID: household,
            currentProfileID: currentProfileID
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
            householdID: household,
            currentProfileID: currentProfileID
        )

        XCTAssertEqual(result.tasks.map(\.id), [dishes.id])
        XCTAssertEqual(result.completions.map(\.id), [privateDone.id])
        XCTAssertEqual(result.remotelyDeleted, [journal.id, journalDone.id])
    }

    func testNewCompletionsJoinTheHouseholdOnceAndPendingDeletionsStayGone() {
        let dishes = task("Dishes")
        let known = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 1))
        let fresh = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 3))
        let undone = TestFixtures.completion(taskId: dishes.id, at: TestFixtures.date(2026, 1, 2))

        let result = CloudMerge.apply(
            payload(tasks: [dishes], completions: [known, fresh, undone]),
            to: local(tasks: [dishes], completions: [known], pendingDeletions: [undone.id]),
            householdID: household,
            currentProfileID: currentProfileID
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
            householdID: household,
            currentProfileID: currentProfileID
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
            householdID: household,
            currentProfileID: currentProfileID
        )

        XCTAssertEqual(result.tasks.map(\.id), [kept.id])
        XCTAssertTrue(result.completions.isEmpty)
        XCTAssertEqual(result.remotelyDeleted, [deleted.id, undone.id])
    }

    func testSupplyLevelsChangeOnlyWhenTheZoneDiffers() {
        let dishes = task("Dishes", supplies: ["Soap"])
        let personal = task("Skincare", personal: true, supplies: ["Serum"])
        let unchanged = CloudMerge.apply(
            payload(tasks: [dishes], supplyStock: ["Soap": .low, "Serum": .out]),
            to: local(tasks: [dishes, personal], supplyStock: ["Soap": .low, "Sponges": .out, "Serum": .inStock]),
            householdID: household,
            currentProfileID: currentProfileID
        )
        XCTAssertNil(unchanged.supplyStock)

        let changed = CloudMerge.apply(
            payload(tasks: [dishes], supplyStock: ["Soap": .out, "Serum": .out]),
            to: local(tasks: [dishes, personal], supplyStock: ["Soap": .low, "Sponges": .out, "Serum": .inStock]),
            householdID: household,
            currentProfileID: currentProfileID
        )
        XCTAssertEqual(changed.supplyStock, ["Soap": .out, "Sponges": .out, "Serum": .inStock])
    }

    func testOtherUserCompletionSpoofingCurrentProfileOrNilIsDropped() {
        let dishes = task("Dishes")
        let housemateID = UUID()
        let spoofedProfile = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 5), profileId: currentProfileID
        )
        let spoofedNil = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 4), profileId: nil
        )
        let housemate = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 3), profileId: housemateID
        )
        let sameAppleID = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 2), profileId: currentProfileID
        )
        let legacySameAppleID = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 1), profileId: nil
        )

        let result = CloudMerge.apply(
            payload(
                tasks: [dishes],
                completions: [spoofedProfile, spoofedNil, housemate, sameAppleID, legacySameAppleID],
                otherUserCreatedCompletionIDs: [spoofedProfile.id, spoofedNil.id, housemate.id]
            ),
            to: local(tasks: [dishes]),
            householdID: household,
            currentProfileID: currentProfileID
        )

        XCTAssertEqual(result.completions.map(\.id), [housemate.id, sameAppleID.id, legacySameAppleID.id])
        XCTAssertEqual(result.tasks.first?.lastCompleted, housemate.completedAt,
                       "Dropped spoofed completions must not advance task lastCompleted")
    }

    func testPreviouslyImportedSpoofIsEvictedWhileLocallyOwnedTamperedCopySurvives() {
        let dishes = task("Dishes")
        let cachedSpoof = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 3), profileId: currentProfileID, householdId: household
        )
        let cachedNilSpoof = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 2), profileId: nil, householdId: household
        )
        let genuineLocal = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 1), xp: 20, profileId: currentProfileID, householdId: household
        )
        let tamperedRemote = TaskCompletion(
            id: genuineLocal.id,
            taskId: dishes.id,
            taskName: dishes.name,
            completedAt: genuineLocal.completedAt,
            xpEarned: 9999,
            streakBonus: 0,
            notes: nil,
            profileId: currentProfileID
        )

        let result = CloudMerge.apply(
            payload(
                tasks: [dishes],
                completions: [cachedSpoof, cachedNilSpoof, tamperedRemote],
                recordIDs: [dishes.id, cachedSpoof.id, cachedNilSpoof.id, genuineLocal.id],
                otherUserCreatedCompletionIDs: [cachedSpoof.id, cachedNilSpoof.id],
                otherUserModifiedCompletionIDs: [cachedSpoof.id, cachedNilSpoof.id, genuineLocal.id]
            ),
            to: local(tasks: [dishes], completions: [cachedSpoof, cachedNilSpoof, genuineLocal]),
            householdID: household,
            currentProfileID: currentProfileID
        )

        XCTAssertEqual(result.completions.map(\.id), [genuineLocal.id])
        XCTAssertEqual(result.completions.first?.xpEarned, 20, "Genuine local copy is preserved untouched")
        XCTAssertEqual(result.tasks.first?.lastCompleted, genuineLocal.completedAt)
    }

    func testCorrectedRemoteCompletionReplacesEvictedCachedSpoofInSamePull() {
        let dishes = task("Dishes")
        let housemateID = UUID()
        let cachedSpoof = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 3), profileId: currentProfileID, householdId: household
        )
        var correctedRemote = cachedSpoof
        correctedRemote.profileId = housemateID

        let result = CloudMerge.apply(
            payload(
                tasks: [dishes],
                completions: [correctedRemote],
                recordIDs: [dishes.id, cachedSpoof.id],
                otherUserCreatedCompletionIDs: [cachedSpoof.id]
            ),
            to: local(tasks: [dishes], completions: [cachedSpoof]),
            householdID: household,
            currentProfileID: currentProfileID
        )

        XCTAssertEqual(result.completions.map(\.id), [cachedSpoof.id])
        XCTAssertEqual(result.completions.first?.profileId, housemateID)
    }

    func testSpoofedCompletionCreditingAnotherMemberIsRejectedOnPeerDevice() {
        let dishes = task("Dishes")
        let memberA = UUID()
        let memberB = UUID()
        let genuineA = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 3), profileId: memberA
        )
        let spoofedA = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 4), profileId: memberA
        )

        let result = CloudMerge.apply(
            payload(
                tasks: [dishes],
                completions: [genuineA, spoofedA],
                recordIDs: [dishes.id, genuineA.id, spoofedA.id],
                profileCreators: [memberA: "_userA", memberB: "_userB"],
                completionAuthorship: [
                    genuineA.id: .init(creator: "_userA", lastModifier: "_userA"),
                    spoofedA.id: .init(creator: "_userB", lastModifier: "_userB"),
                ]
            ),
            to: local(tasks: [dishes]),
            householdID: household,
            currentProfileID: currentProfileID
        )

        XCTAssertEqual(result.completions.map(\.id), [genuineA.id])
    }

    func testTamperedOtherMemberCompletionRejectedEvenWithoutProfile() {
        let dishes = task("Dishes")
        let memberA = UUID()
        let tampered = TestFixtures.completion(
            taskId: dishes.id, at: TestFixtures.date(2026, 1, 4), profileId: memberA
        )

        let result = CloudMerge.apply(
            payload(
                tasks: [dishes],
                completions: [tampered],
                recordIDs: [dishes.id, tampered.id],
                completionAuthorship: [
                    tampered.id: .init(creator: "_userA", lastModifier: "_userB"),
                ]
            ),
            to: local(tasks: [dishes]),
            householdID: household,
            currentProfileID: currentProfileID
        )

        XCTAssertTrue(result.completions.isEmpty)
    }

    func testUnsentTaskEditAndSupplyLevelSurvivePull() {
        var localDishes = task("Wash dishes", supplies: ["Soap", "Sponges"])
        localDishes.isActive = false
        var remoteDishes = localDishes
        remoteDishes.name = "Dishes"
        remoteDishes.isActive = true

        let localLaundry = task("Laundry")
        var remoteLaundry = localLaundry
        remoteLaundry.name = "Fold laundry"

        let result = CloudMerge.apply(
            payload(
                tasks: [remoteDishes, remoteLaundry],
                supplyStock: ["Soap": .inStock, "Sponges": .low]
            ),
            to: local(
                tasks: [localDishes, localLaundry],
                supplyStock: ["Soap": .out, "Sponges": .inStock],
                unsentTaskIDs: [localDishes.id],
                unsentSupplyNames: ["Soap"]
            ),
            householdID: household,
            currentProfileID: currentProfileID
        )

        let mergedDishes = result.tasks.first { $0.id == localDishes.id }
        let mergedLaundry = result.tasks.first { $0.id == localLaundry.id }
        XCTAssertEqual(mergedDishes?.name, "Wash dishes")
        XCTAssertEqual(mergedDishes?.isActive, false)
        XCTAssertEqual(mergedLaundry?.name, "Fold laundry")
        XCTAssertEqual(result.supplyStock, ["Soap": .out, "Sponges": .low])
    }

    func testUnsentTaskEditKeepsLocalFieldsWhileAdvancingLastCompletedFromMergedHistory() {
        var localDishes = task("Wash dishes", supplies: ["Soap"])
        localDishes.lastCompleted = TestFixtures.date(2026, 1, 1)
        localDishes.scheduledOverrideDate = TestFixtures.date(2026, 1, 5)
        var remoteDishes = localDishes
        remoteDishes.name = "Dishes"
        remoteDishes.scheduledOverrideDate = nil
        let housemateDone = TestFixtures.completion(
            taskId: localDishes.id, at: TestFixtures.date(2026, 1, 2), profileId: UUID(), householdId: household
        )

        let result = CloudMerge.apply(
            payload(tasks: [remoteDishes], completions: [housemateDone]),
            to: local(tasks: [localDishes], unsentTaskIDs: [localDishes.id]),
            householdID: household,
            currentProfileID: currentProfileID
        )

        let merged = result.tasks.first { $0.id == localDishes.id }
        XCTAssertEqual(merged?.name, "Wash dishes")
        XCTAssertEqual(merged?.lastCompleted, housemateDone.completedAt)
        XCTAssertNil(merged?.scheduledOverrideDate)
    }

    func testUnsentTaskEditAdoptsNewerCloudTimestampWhenCompletionHistoryMissing() {
        var localDishes = task("Wash dishes")
        localDishes.lastCompleted = TestFixtures.date(2026, 1, 1)
        localDishes.scheduledOverrideDate = TestFixtures.date(2026, 1, 5)
        var remoteDishes = localDishes
        remoteDishes.name = "Dishes"
        remoteDishes.lastCompleted = TestFixtures.date(2026, 1, 3)
        remoteDishes.scheduledOverrideDate = nil

        let result = CloudMerge.apply(
            payload(tasks: [remoteDishes]),
            to: local(tasks: [localDishes], unsentTaskIDs: [localDishes.id]),
            householdID: household,
            currentProfileID: currentProfileID
        )

        let merged = result.tasks.first { $0.id == localDishes.id }
        XCTAssertEqual(merged?.name, "Wash dishes")
        XCTAssertEqual(merged?.lastCompleted, TestFixtures.date(2026, 1, 3))
        XCTAssertNil(merged?.scheduledOverrideDate)
    }
}
