import XCTest
import CloudKit
@testable import ADultingHD

// CKRecord ↔ model round-trip tests. These create CKRecord objects entirely
// in-memory — no CKContainer, no network — so they run in any build
// environment including unsigned CI builds (CODE_SIGNING_ALLOWED=NO).
final class CloudKitRecordTests: XCTestCase {

    private let zone = CKRecordZone(zoneName: "TestZone")

    func testCompletionCarriesItsConsistencyBonuses() throws {
        var completion = TestFixtures.completion()
        completion.periodBonuses = ["daily": 25, "weekly": 50]
        let decoded = try XCTUnwrap(TaskCompletion(from: completion.toCKRecord(zoneID: zone.zoneID)))
        XCTAssertEqual(decoded.periodBonuses, ["daily": 25, "weekly": 50])

        let none = try XCTUnwrap(TaskCompletion(from: TestFixtures.completion().toCKRecord(zoneID: zone.zoneID)))
        XCTAssertNil(none.periodBonuses, "A record without the field decodes as before")
    }

    func testSupplyStockRecordRoundTripsAndNamesAreStable() throws {
        let record = SupplyStockRecord.record(supply: "Dish soap 🧼", stock: .low, zoneID: zone.zoneID)
        let decoded = try XCTUnwrap(SupplyStockRecord.decode(record))
        XCTAssertEqual(decoded.supply, "Dish soap 🧼")
        XCTAssertEqual(decoded.stock, .low)
        XCTAssertEqual(record.recordID, SupplyStockRecord.recordID(for: "Dish soap 🧼", zoneID: zone.zoneID))
        XCTAssertNotEqual(record.recordID, SupplyStockRecord.recordID(for: "Sponges", zoneID: zone.zoneID))
        XCTAssertTrue(record.recordID.recordName.allSatisfy { $0.isASCII })

        record["stock"] = "Plenty" as CKRecordValue
        XCTAssertNil(SupplyStockRecord.decode(record), "An unknown level is ignored")
    }

    /// Pinned from the pre-helper implementation (SHA-256 of the UTF-8 name,
    /// `%02x` per byte). A different name would duplicate the CloudKit record.
    func testSupplyRecordNameIsPinned() {
        XCTAssertEqual(
            SupplyStockRecord.recordID(for: "Paper towels", zoneID: zone.zoneID).recordName,
            "supply-4e12fbcfae7b25a1c416bd148a4fe092c5ef1f4d164b819a60acca06c7f4e210"
        )
    }

    func testHouseholdShareDiagnosticNamesRejectedSchemaField() {
        let error = CloudKitSyncError.shareCreationFailed(
            detail: "Cannot create or modify field 'room' in production schema | recordName=private-id"
        )

        let diagnostic = householdShareDiagnostic(for: error)

        XCTAssertEqual(diagnostic.message, "We couldn’t prepare the invite. Please try again later.")
        XCTAssertEqual(diagnostic.code, "INV-SCHEMA-ROOM")
        XCTAssertTrue(diagnostic.copyText.contains("recordName=private-id"))
        XCTAssertFalse(diagnostic.message.contains("recordName"))
    }

    func testHouseholdShareDiagnosticExplainsUnavailableICloud() {
        let error = CloudKitSyncError.iCloudUnavailable(status: "noAccount")

        let diagnostic = householdShareDiagnostic(for: error)

        XCTAssertEqual(diagnostic.message, "Sign in to iCloud to invite people.")
        XCTAssertEqual(diagnostic.code, "INV-ICLOUD")
    }

    func testRecipientDiagnosticsAreFriendlyAndKeepDetailsSeparate() {
        let unavailable = householdShareDiagnostic(
            for: CloudKitSyncError.iCloudUnavailable(status: "iCloud account status: noAccount"),
            context: .join
        )
        XCTAssertEqual(unavailable.message, "Sign in to iCloud to join this household.")
        XCTAssertTrue(unavailable.technicalDetails.contains("status:"))

        let offline = householdShareDiagnostic(for: CKError(.networkUnavailable), context: .openInvite)
        XCTAssertEqual(offline.message, "Couldn’t reach iCloud. Check your connection and try again.")
        XCTAssertEqual(offline.code, "INV-CK-\(CKError.Code.networkUnavailable.rawValue)")

        let gone = householdShareDiagnostic(for: CKError(.unknownItem), context: .openInvite)
        XCTAssertEqual(gone.message, "This invitation is no longer valid. Ask for a new one.")

        let wrapped = householdShareDiagnostic(
            for: CloudKitSyncError.shareCreationFailed(underlying: CKError(.networkFailure)),
            context: .merge
        )
        XCTAssertEqual(wrapped.message, "Couldn’t reach iCloud. Check your connection and try again.")

        for diagnostic in [unavailable, offline, gone, wrapped] {
            XCTAssertFalse(diagnostic.message.contains("status:"))
            XCTAssertFalse(diagnostic.message.contains(diagnostic.code))
        }
    }

    func testHouseholdShareDiagnosticFallbackCodeIsStable() {
        let error = CloudKitSyncError.shareCreationFailed(detail: "Unexpected server response")

        let first = householdShareDiagnostic(for: error)
        let second = householdShareDiagnostic(for: error)

        XCTAssertEqual(first.code, second.code)
        XCTAssertTrue(first.code.hasPrefix("INV-"))
        XCTAssertEqual(first.code.count, 12)
    }

    func testCloudKitBatchRequestFailureRecognizesAtomicFailureCode() {
        let error = NSError(
            domain: CKErrorDomain,
            code: CKError.Code.batchRequestFailed.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Atomic failure"]
        )

        XCTAssertTrue(CloudKitSync.isAtomicCloudKitFailure(error))
    }

    func testCloudKitBatchRequestFailureRejectsActionableCloudKitError() {
        let error = NSError(
            domain: CKErrorDomain,
            code: CKError.Code.invalidArguments.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Cannot create or modify field 'room'"]
        )

        XCTAssertFalse(CloudKitSync.isAtomicCloudKitFailure(error))
    }

    // MARK: - HouseholdTask

    func testTaskRoundTrip_minimal() {
        let task = HouseholdTask(
            id: UUID(), name: "Wash dishes", description: "Clean all dishes",
            room: "Kitchen", frequency: .daily, estimatedMinutes: 20,
            difficulty: .easy, supplies: [], isActive: true
        )
        let record = task.toCKRecord(zoneID: zone.zoneID)
        guard let decoded = HouseholdTask(from: record) else {
            XCTFail("decode returned nil"); return
        }
        XCTAssertEqual(decoded.id, task.id)
        XCTAssertEqual(decoded.name, task.name)
        XCTAssertEqual(decoded.description, task.description)
        XCTAssertEqual(decoded.category, task.category)
        XCTAssertEqual(decoded.frequency, task.frequency)
        XCTAssertEqual(decoded.estimatedMinutes, task.estimatedMinutes)
        XCTAssertEqual(decoded.difficulty, task.difficulty)
        XCTAssertEqual(decoded.isActive, true)
        XCTAssertNil(decoded.lastCompleted)
        XCTAssertNil(decoded.defaultAssigneeId)
        XCTAssertFalse(decoded.isPersonal)
        XCTAssertTrue(decoded.scheduledWeekdays.isEmpty)
        XCTAssertTrue(decoded.checklist.isEmpty)
    }

    func testTaskRoundTrip_allOptionalFields() {
        let assigneeId = UUID()
        let checklist = [
            ChecklistItem(id: UUID(), text: "Step 1", instructions: "Do this"),
            ChecklistItem(id: UUID(), text: "Step 2", instructions: "Then that"),
        ]
        var task = HouseholdTask(
            id: UUID(), name: "Mow lawn", description: "Cut the grass",
            room: "Outdoor", frequency: .weekly, estimatedMinutes: 45,
            difficulty: .medium, supplies: ["Fuel", "Ear protection"],
            isActive: false, lastCompleted: Date(timeIntervalSince1970: 1_700_000_000)
        )
        task.defaultAssigneeId = assigneeId
        task.isPersonal = true
        task.scheduledWeekdays = [2, 6]
        task.checklist = checklist

        let record = task.toCKRecord(zoneID: zone.zoneID)
        guard let decoded = HouseholdTask(from: record) else {
            XCTFail("decode returned nil"); return
        }
        XCTAssertEqual(decoded.supplies, ["Fuel", "Ear protection"])
        XCTAssertEqual(decoded.isActive, false)
        XCTAssertNotNil(decoded.lastCompleted)
        XCTAssertEqual(decoded.defaultAssigneeId, assigneeId)
        XCTAssertTrue(decoded.isPersonal)
        XCTAssertEqual(decoded.scheduledWeekdays, [2, 6])
        XCTAssertEqual(decoded.checklist.count, 2)
        XCTAssertEqual(decoded.checklist[0].text, "Step 1")
        XCTAssertEqual(decoded.checklist[1].instructions, "Then that")
    }

    func testTaskRoundTrip_customRoomAndNoScheduleUsesAdditiveFields() throws {
        var task = HouseholdTask(
            id: UUID(), name: "Sort costumes", description: "",
            room: nil, frequency: .unscheduled, estimatedMinutes: 20,
            difficulty: .medium, supplies: [], isActive: true
        )
        task.room = "Costume Closet"

        let record = task.toCKRecord(zoneID: zone.zoneID)
        let decoded = try XCTUnwrap(HouseholdTask(from: record))

        XCTAssertEqual(record["room"] as? String, "Costume Closet")
        XCTAssertEqual(record["category"] as? String, "General")
        XCTAssertEqual(record["scheduleFrequency"] as? String, "No Schedule")
        XCTAssertEqual(record["frequency"] as? String, "Weekly")
        XCTAssertEqual(decoded.room, "Costume Closet")
        XCTAssertEqual(decoded.frequency, .unscheduled)
    }

    func testTaskDecode_legacyUnknownCategoryRemainsReadable() throws {
        let record = CKRecord(
            recordType: RecordType.task,
            recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zone.zoneID)
        )
        record["name"] = "Sweep the conservatory" as CKRecordValue
        record["category"] = "Conservatory" as CKRecordValue
        record["frequency"] = "Monthly" as CKRecordValue
        record["difficulty"] = Difficulty.easy.rawValue as CKRecordValue

        let decoded = try XCTUnwrap(HouseholdTask(from: record))

        XCTAssertEqual(decoded.room, "Conservatory")
        XCTAssertEqual(decoded.frequency, .monthly)
    }

    func testTaskDecode_prefersLegacyPlanningFieldsWhenOlderClientEditsThem() throws {
        var task = HouseholdTask(
            id: UUID(), name: "Clean studio", description: "",
            room: "Office", frequency: .unscheduled, estimatedMinutes: 20,
            difficulty: .medium, supplies: [], isActive: true
        )
        task.room = "Art Studio"
        let record = task.toCKRecord(zoneID: zone.zoneID)

        // Simulate a legacy client's `.changedKeys` save. It knows only these
        // fields, so the additive values and their snapshots remain untouched.
        record["category"] = TaskCategory.garage.rawValue as CKRecordValue
        record["frequency"] = TaskFrequency.monthly.rawValue as CKRecordValue

        let decoded = try XCTUnwrap(HouseholdTask(from: record))

        XCTAssertEqual(decoded.room, TaskCategory.garage.rawValue)
        XCTAssertEqual(decoded.frequency, .monthly)
    }

    func testTaskDecode_keepsAdditivePlanningFieldsWhenLegacySnapshotsMatch() throws {
        var task = HouseholdTask(
            id: UUID(), name: "Sort costumes", description: "",
            room: nil, frequency: .unscheduled, estimatedMinutes: 20,
            difficulty: .medium, supplies: [], isActive: true
        )
        task.room = "Costume Closet"

        let decoded = try XCTUnwrap(HouseholdTask(from: task.toCKRecord(zoneID: zone.zoneID)))

        XCTAssertEqual(decoded.room, "Costume Closet")
        XCTAssertEqual(decoded.frequency, .unscheduled)
    }

    func testTaskRoundTrip_monthlyScheduledDay() {
        var task = HouseholdTask(
            id: UUID(), name: "Pay bills", description: "",
            room: "Office", frequency: .monthly, estimatedMinutes: 30,
            difficulty: .easy, supplies: [], isActive: true
        )
        task.scheduledDayOfMonth = 15
        let decoded = HouseholdTask(from: task.toCKRecord(zoneID: zone.zoneID))
        XCTAssertEqual(decoded?.scheduledDayOfMonth, 15)
        XCTAssertNil(decoded?.scheduledMonth)
    }

    func testTaskRoundTrip_yearlyScheduledDayAndMonth() {
        var task = HouseholdTask(
            id: UUID(), name: "Clean gutters", description: "",
            room: "Outdoor", frequency: .yearly, estimatedMinutes: 90,
            difficulty: .hard, supplies: [], isActive: true
        )
        task.scheduledDayOfMonth = 1
        task.scheduledMonth = 4
        let decoded = HouseholdTask(from: task.toCKRecord(zoneID: zone.zoneID))
        XCTAssertEqual(decoded?.scheduledDayOfMonth, 1)
        XCTAssertEqual(decoded?.scheduledMonth, 4)
    }

    // MARK: - Sync fingerprint

    /// `CloudMirror` lists the synced task fields a second time. A field it
    /// misses would never upload; one it adds would make tasks look unsent.
    func testSyncFingerprintChangesExactlyWhenTheRecordDoes() throws {
        let id = try XCTUnwrap(UUID(uuidString: "6B1B2C5E-0F5D-4C0B-9A54-2E6B5A3F7C11"))
        let base = HouseholdTask(
            id: id, name: "Dishes", description: "After dinner", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy, supplies: ["Soap"], isActive: true
        )
        let edits: [(field: String, isSynced: Bool, edit: (inout HouseholdTask) -> Void)] = [
            ("name", true, { $0.name = "Wash dishes" }),
            ("description", true, { $0.description = "" }),
            ("room", true, { $0.room = "Bathroom" }),
            ("frequency", true, { $0.frequency = .weekly }),
            ("estimatedMinutes", true, { $0.estimatedMinutes = 20 }),
            ("difficulty", true, { $0.difficulty = .hard }),
            ("supplies", true, { $0.supplies = [] }),
            ("isActive", true, { $0.isActive = false }),
            ("lastCompleted", true, { $0.lastCompleted = Date(timeIntervalSince1970: 1_700_000_000) }),
            ("defaultAssigneeId", true, { $0.defaultAssigneeId = id }),
            ("isPersonal", true, { $0.isPersonal = true }),
            ("scheduledWeekdays", true, { $0.scheduledWeekdays = [2] }),
            ("scheduledDayOfMonth", true, { $0.scheduledDayOfMonth = 4 }),
            ("scheduledMonth", true, { $0.scheduledMonth = 5 }),
            ("checklist", true, { $0.checklist = [ChecklistItem(id: id, text: "Rinse")] }),
            ("createdAt", false, { $0.createdAt = .distantPast }),
            ("scheduledOverrideDate", false, { $0.scheduledOverrideDate = .distantFuture }),
            ("templateID", false, { $0.templateID = "dishes" }),
            ("createdBy", false, { $0.createdBy = id }),
        ]
        let baseRecord = base.toCKRecord(zoneID: zone.zoneID)
        var coveredKeys: Set<String> = ["planningSchemaVersion"]
        for (field, isSynced, edit) in edits {
            var edited = base
            edit(&edited)
            let record = edited.toCKRecord(zoneID: zone.zoneID)
            let changedKeys = Set(record.allKeys()).union(baseRecord.allKeys()).filter {
                record[$0] as? NSObject != baseRecord[$0] as? NSObject
            }
            coveredKeys.formUnion(changedKeys)
            XCTAssertEqual(!changedKeys.isEmpty, isSynced, "\(field) in the record")
            XCTAssertEqual(
                CloudMirror.fingerprint(of: edited) != CloudMirror.fingerprint(of: base), isSynced, "\(field) in the fingerprint"
            )
        }
        var full = base
        edits.forEach { $0.edit(&full) }
        XCTAssertEqual(
            Set(full.toCKRecord(zoneID: zone.zoneID).allKeys()).union(baseRecord.allKeys()).subtracting(coveredKeys), [],
            "Add new record fields to `edits`"
        )
        // Saved on every device: see `CloudMirror.TaskSyncFields` before changing this.
        XCTAssertEqual(
            CloudMirror.fingerprint(of: base), "5d39faa5e16a271aa815aeef05efa2e3f68749fc3504d583bafeb8f97dbdddcb"
        )
    }

    func testTaskDecode_missingRequiredField_returnsNil() {
        let record = CKRecord(
            recordType: RecordType.task,
            recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zone.zoneID)
        )
        XCTAssertNil(HouseholdTask(from: record))
    }

    func testTaskRecordID_usesTaskUUID() {
        let id = UUID()
        let task = HouseholdTask(
            id: id, name: "Test", description: "", room: nil,
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
        XCTAssertEqual(task.toCKRecord(zoneID: zone.zoneID).recordID.recordName, id.uuidString)
    }

    /// Personal completions never go to the zone, so the flag has no field.
    func testCompletionRecordCarriesNoPersonalField() {
        var completion = TestFixtures.completion()
        completion.isPersonal = true
        let record = completion.toCKRecord(zoneID: zone.zoneID)
        XCTAssertFalse(record.allKeys().contains("isPersonal"))
        XCTAssertEqual(TaskCompletion(from: record)?.isPersonal, false)
    }

    func testTaskRecord_omitsUndeployedRecurrenceFields() {
        var task = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: nil,
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
        task.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        task.scheduledOverrideDate = Date(timeIntervalSince1970: 1_700_500_000)

        let record = task.toCKRecord(zoneID: zone.zoneID)
        let decoded = HouseholdTask(from: record)

        XCTAssertNil(record["createdAt"])
        XCTAssertNil(record["scheduledOverrideDate"])
        XCTAssertNil(decoded?.scheduledOverrideDate)
    }

    func testTaskDecode_readsLegacyChecklistArray() throws {
        let task = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: nil,
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
        let record = task.toCKRecord(zoneID: zone.zoneID)
        let checklist = [ChecklistItem(text: "Step 1")]
        record["checklist"] = try JSONEncoder().encode(checklist) as CKRecordValue

        let decoded = try XCTUnwrap(HouseholdTask(from: record))

        XCTAssertEqual(decoded.checklist, checklist)
    }

    // MARK: - TaskCompletion

    func testCompletionRoundTrip() {
        let profileId = UUID()
        let oneTimeDueDate = Date(timeIntervalSince1970: 1_699_900_000)
        let completion = TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Vacuum living room",
            completedAt: Date(timeIntervalSince1970: 1_700_000_000),
            xpEarned: 25, streakBonus: 5, notes: "Did the stairs too",
            profileId: profileId,
            oneTimeDueDate: oneTimeDueDate
        )
        let record = completion.toCKRecord(zoneID: zone.zoneID)
        guard let decoded = TaskCompletion(from: record) else {
            XCTFail("decode returned nil"); return
        }
        XCTAssertEqual(decoded.id, completion.id)
        XCTAssertEqual(decoded.taskId, completion.taskId)
        XCTAssertEqual(decoded.taskName, completion.taskName)
        XCTAssertEqual(decoded.completedAt, completion.completedAt)
        XCTAssertEqual(decoded.xpEarned, completion.xpEarned)
        XCTAssertEqual(decoded.streakBonus, completion.streakBonus)
        XCTAssertEqual(decoded.notes, completion.notes)
        XCTAssertEqual(decoded.profileId, profileId)
        XCTAssertEqual(decoded.oneTimeDueDate, oneTimeDueDate)
    }

    func testCompletionRoundTrip_nilOptionals() {
        let completion = TaskCompletion(
            id: UUID(), taskId: UUID(), taskName: "Take out trash",
            completedAt: Date(), xpEarned: 10, streakBonus: 0,
            notes: nil, profileId: nil
        )
        let decoded = TaskCompletion(from: completion.toCKRecord(zoneID: zone.zoneID))
        XCTAssertNotNil(decoded)
        XCTAssertNil(decoded?.notes)
        XCTAssertNil(decoded?.profileId)
    }

    func testCompletionRecordID_usesCompletionUUID() {
        let id = UUID()
        let completion = TaskCompletion(
            id: id, taskId: UUID(), taskName: "Test", completedAt: Date(),
            xpEarned: 10, streakBonus: 0, notes: nil, profileId: nil
        )
        XCTAssertEqual(completion.toCKRecord(zoneID: zone.zoneID).recordID.recordName, id.uuidString)
    }

    // MARK: - UserProfile

    func testProfileRoundTrip() {
        var profile = UserProfile()
        profile.id = UUID()
        profile.name = "Alice"
        profile.avatar = "cat"
        profile.totalXP = 1500
        profile.coins = 42
        profile.currentStreak = 7
        profile.longestStreak = 21
        profile.totalTasksCompleted = 55
        profile.joinDate = Date(timeIntervalSince1970: 1_600_000_000)
        profile.lastActiveDate = Date(timeIntervalSince1970: 1_700_000_000)
        profile.unlockedAchievements = ["first_task", "streak_7", "level_5"]

        guard let decoded = UserProfile(from: profile.toCKRecord(zoneID: zone.zoneID)) else {
            XCTFail("decode returned nil"); return
        }
        XCTAssertEqual(decoded.id, profile.id)
        XCTAssertEqual(decoded.name, profile.name)
        XCTAssertEqual(decoded.avatar, profile.avatar)
        XCTAssertEqual(decoded.totalXP, profile.totalXP)
        XCTAssertEqual(decoded.coins, profile.coins)
        XCTAssertEqual(decoded.currentStreak, profile.currentStreak)
        XCTAssertEqual(decoded.longestStreak, profile.longestStreak)
        XCTAssertEqual(decoded.totalTasksCompleted, profile.totalTasksCompleted)
        XCTAssertEqual(decoded.unlockedAchievements, profile.unlockedAchievements)
        XCTAssertNotNil(decoded.lastActiveDate)
    }

    func testProfileRoundTrip_nilLastActiveDate() {
        var profile = UserProfile()
        profile.id = UUID()
        profile.name = "Bob"
        profile.lastActiveDate = nil
        let decoded = UserProfile(from: profile.toCKRecord(zoneID: zone.zoneID))
        XCTAssertNotNil(decoded)
        XCTAssertNil(decoded?.lastActiveDate)
    }

    func testProfileDecode_missingRequiredFields_returnsNil() {
        let record = CKRecord(
            recordType: RecordType.profile,
            recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: zone.zoneID)
        )
        XCTAssertNil(UserProfile(from: record))
    }

    func testTaskDecodeClampsExtremeEstimatedMinutes() throws {
        let baseTask = HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 15, difficulty: .easy, supplies: [], isActive: true
        )
        let maxRecord = baseTask.toCKRecord(zoneID: zone.zoneID)
        maxRecord["estimatedMinutes"] = Int.max as CKRecordValue
        XCTAssertEqual(try XCTUnwrap(HouseholdTask(from: maxRecord)).estimatedMinutes, HouseholdTask.maxEstimatedMinutes)

        for negative in [Int.min, -1] {
            let minRecord = baseTask.toCKRecord(zoneID: zone.zoneID)
            minRecord["estimatedMinutes"] = negative as CKRecordValue
            XCTAssertEqual(try XCTUnwrap(HouseholdTask(from: minRecord)).estimatedMinutes, 0)
        }
    }

    func testCompletionDecodeClampsExtremeXPAndBonuses() throws {
        let base = TestFixtures.completion()
        let maxRecord = base.toCKRecord(zoneID: zone.zoneID)
        maxRecord["xpEarned"] = Int.max as CKRecordValue
        maxRecord["streakBonus"] = Int.max as CKRecordValue
        maxRecord["periodBonuses"] = try JSONEncoder().encode([
            "daily": Int.max, "weekly": Int.min, "monthly": -10,
        ]) as CKRecordValue
        let decodedMax = try XCTUnwrap(TaskCompletion(from: maxRecord))
        XCTAssertEqual(decodedMax.xpEarned, TaskCompletion.maxXPEarned)
        XCTAssertEqual(decodedMax.streakBonus, TaskCompletion.maxStreakBonus)
        XCTAssertEqual(decodedMax.periodBonuses, [
            "daily": TaskCompletion.maxPeriodBonus, "weekly": 0, "monthly": 0,
        ])

        let minRecord = base.toCKRecord(zoneID: zone.zoneID)
        minRecord["xpEarned"] = Int.min as CKRecordValue
        minRecord["streakBonus"] = -5 as CKRecordValue
        let decodedMin = try XCTUnwrap(TaskCompletion(from: minRecord))
        XCTAssertEqual(decodedMin.xpEarned, 0)
        XCTAssertEqual(decodedMin.streakBonus, 0)
    }

    func testProfileDecodeClampsExtremeCounters() throws {
        var profile = UserProfile()
        profile.name = "Remote"
        let maxRecord = profile.toCKRecord(zoneID: zone.zoneID)
        maxRecord["totalXP"] = Int.max as CKRecordValue
        maxRecord["coins"] = Int.max as CKRecordValue
        maxRecord["currentStreak"] = Int.max as CKRecordValue
        maxRecord["longestStreak"] = Int.max as CKRecordValue
        maxRecord["totalTasksCompleted"] = Int.max as CKRecordValue
        let decodedMax = try XCTUnwrap(UserProfile(from: maxRecord))
        XCTAssertEqual(decodedMax.totalXP, UserProfile.maxTotalXP)
        XCTAssertEqual(decodedMax.coins, UserProfile.maxCoins)
        XCTAssertEqual(decodedMax.currentStreak, UserProfile.maxStreak)
        XCTAssertEqual(decodedMax.longestStreak, UserProfile.maxStreak)
        XCTAssertEqual(decodedMax.totalTasksCompleted, UserProfile.maxTasksCompleted)
        XCTAssertGreaterThan(decodedMax.level, 0)

        let minRecord = profile.toCKRecord(zoneID: zone.zoneID)
        minRecord["totalXP"] = Int.min as CKRecordValue
        minRecord["coins"] = -1 as CKRecordValue
        minRecord["currentStreak"] = Int.min as CKRecordValue
        minRecord["longestStreak"] = -20 as CKRecordValue
        minRecord["totalTasksCompleted"] = Int.min as CKRecordValue
        let decodedMin = try XCTUnwrap(UserProfile(from: minRecord))
        XCTAssertEqual(decodedMin.totalXP, 0)
        XCTAssertEqual(decodedMin.coins, 0)
        XCTAssertEqual(decodedMin.currentStreak, 0)
        XCTAssertEqual(decodedMin.longestStreak, 0)
        XCTAssertEqual(decodedMin.totalTasksCompleted, 0)
        XCTAssertEqual(decodedMin.level, 0)

        let inconsistentStreakRecord = profile.toCKRecord(zoneID: zone.zoneID)
        inconsistentStreakRecord["currentStreak"] = 12 as CKRecordValue
        inconsistentStreakRecord["longestStreak"] = 3 as CKRecordValue
        let decodedInconsistent = try XCTUnwrap(UserProfile(from: inconsistentStreakRecord))
        XCTAssertEqual(decodedInconsistent.currentStreak, 12)
        XCTAssertEqual(decodedInconsistent.longestStreak, 12)
    }
}
