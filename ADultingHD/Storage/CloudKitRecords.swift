import CryptoKit
import Foundation
import CloudKit

// Pure mapping between the app's models and CloudKit records. Transport
// lives in CloudKitSync.

private let sharedJSONEncoder = JSONEncoder()
private let sharedJSONDecoder = JSONDecoder()

// MARK: - CKRecord conversions

/// One supply's stock level in a shared household. The record name is a hash
/// of the supply's name, so every member's device writes the same record and
/// any name (spaces, emoji, any length) makes a valid record name.
enum SupplyStockRecord {
    static func recordID(for supply: String, zoneID: CKRecordZone.ID) -> CKRecord.ID {
        let digest = SHA256.hash(data: Data(supply.utf8)).map { String(format: "%02x", $0) }.joined()
        return CKRecord.ID(recordName: "supply-" + digest, zoneID: zoneID)
    }

    static func record(
        supply: String, stock: SupplyStock, zoneID: CKRecordZone.ID, parentRecordID: CKRecord.ID? = nil
    ) -> CKRecord {
        let record = CKRecord(recordType: RecordType.supplyStock, recordID: recordID(for: supply, zoneID: zoneID))
        if let parentRecordID {
            record.parent = CKRecord.Reference(recordID: parentRecordID, action: .none)
        }
        record["supply"] = supply as CKRecordValue
        record["stock"] = stock.rawValue as CKRecordValue
        return record
    }

    static func records(
        _ stock: [String: SupplyStock], zoneID: CKRecordZone.ID, parentRecordID: CKRecord.ID? = nil
    ) -> [CKRecord] {
        stock.map { record(supply: $0.key, stock: $0.value, zoneID: zoneID, parentRecordID: parentRecordID) }
    }

    /// The supply and its level; nil for anything else or an unknown level.
    static func decode(_ record: CKRecord) -> (supply: String, stock: SupplyStock)? {
        guard record.recordType == RecordType.supplyStock,
              let supply = record["supply"] as? String,
              let stock = (record["stock"] as? String).flatMap(SupplyStock.init(rawValue:)) else { return nil }
        return (supply, stock)
    }
}

/// A privacy-preserving CloudKit marker for a task that was removed from the
/// shared household because it became personal. The marker carries only the
/// task UUID, so other household members can remove an old shared copy without
/// receiving the task's name, schedule, notes, or checklist.
struct PersonalTaskTombstone {
    private static let recordNamePrefix = "personal-task-"
    let taskID: UUID

    static func recordID(for taskID: UUID, zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: recordNamePrefix + taskID.uuidString, zoneID: zoneID)
    }

    func toCKRecord(zoneID: CKRecordZone.ID, parentRecordID: CKRecord.ID? = nil) -> CKRecord {
        let record = CKRecord(
            recordType: RecordType.personalTaskTombstone,
            recordID: Self.recordID(for: taskID, zoneID: zoneID)
        )
        if let parentRecordID {
            record.parent = CKRecord.Reference(recordID: parentRecordID, action: .none)
        }
        // CloudKit does not allow an empty custom record type to be promoted
        // from Development to Production. Keep the marker privacy-preserving
        // by storing only the task UUID (the same value already encoded in
        // the record ID); no task content crosses the household boundary.
        record["taskId"] = taskID.uuidString as CKRecordValue
        return record
    }

    static func taskID(from record: CKRecord) -> UUID? {
        guard record.recordType == RecordType.personalTaskTombstone else { return nil }
        guard record.recordID.recordName.hasPrefix(recordNamePrefix) else { return nil }
        return UUID(uuidString: String(record.recordID.recordName.dropFirst(recordNamePrefix.count)))
    }
}

extension HouseholdTask {
    func toCKRecord(zoneID: CKRecordZone.ID, parentRecordID: CKRecord.ID? = nil) -> CKRecord {
        let recordID = CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
        let r = CKRecord(recordType: RecordType.task, recordID: recordID)
        if let parentRecordID {
            r.parent = CKRecord.Reference(recordID: parentRecordID, action: .none)
        }
        r["name"]             = name as CKRecordValue
        r["taskDescription"]  = description as CKRecordValue
        r["room"]             = HouseholdTask.normalizedRoom(room) as CKRecordValue?
        r["category"]         = category.rawValue as CKRecordValue
        r["scheduleFrequency"] = frequency.rawValue as CKRecordValue
        let legacyFrequency = frequency == .unscheduled ? TaskFrequency.weekly.rawValue : frequency.rawValue
        r["frequency"]        = legacyFrequency as CKRecordValue
        // These snapshots let a newer client detect a later `.changedKeys`
        // update from an older client. Without them, stale additive fields
        // would silently shadow legacy category/frequency edits.
        r["planningSchemaVersion"] = 1 as CKRecordValue
        r["legacyCategorySnapshot"] = category.rawValue as CKRecordValue
        r["legacyFrequencySnapshot"] = legacyFrequency as CKRecordValue
        r["estimatedMinutes"] = estimatedMinutes as CKRecordValue
        r["difficulty"]       = difficulty.rawValue as CKRecordValue
        r["supplies"]         = supplies as CKRecordValue
        r["isActive"]         = (isActive ? 1 : 0) as CKRecordValue
        r["lastCompleted"]    = lastCompleted as CKRecordValue?
        r["defaultAssigneeId"] = defaultAssigneeId?.uuidString as CKRecordValue?
        // Personal tasks are filtered before upload. Keep the field available
        // for defensive round-trips, but omit the false value so existing
        // CloudKit schemas continue to accept ordinary household records.
        if isPersonal {
            r["isPersonal"] = 1 as CKRecordValue
        }
        r["scheduledWeekdays"] = scheduledWeekdays.isEmpty ? nil : scheduledWeekdays as CKRecordValue?
        r["scheduledDayOfMonth"] = scheduledDayOfMonth as CKRecordValue?
        r["scheduledMonth"] = scheduledMonth as CKRecordValue?
        r["checklist"] = checklist.isEmpty ? nil : (try? sharedJSONEncoder.encode(checklist)) as CKRecordValue?
        return r
    }

    init?(from record: CKRecord) {
        guard
            let uuidString = record.recordID.recordName.nilIfEmpty,
            let id = UUID(uuidString: uuidString),
            let name = record["name"] as? String
        else { return nil }

        let planningSchemaVersion = record["planningSchemaVersion"] as? Int ?? 0
        let preferredFrequency = record["scheduleFrequency"] as? String
        let legacyFrequency = record["frequency"] as? String
        let legacyFrequencySnapshot = record["legacyFrequencySnapshot"] as? String
        let legacyFrequencyWasEdited = planningSchemaVersion > 0
            && legacyFrequencySnapshot != nil
            && legacyFrequency != legacyFrequencySnapshot
        let frequency = (legacyFrequencyWasEdited ? legacyFrequency : preferredFrequency)
            .flatMap(TaskFrequency.init(rawValue:))
            ?? legacyFrequency.flatMap(TaskFrequency.init(rawValue:))
            ?? .unscheduled
        let difficulty = (record["difficulty"] as? Int).flatMap(Difficulty.init(rawValue:)) ?? .medium
        let preferredRoom = HouseholdTask.normalizedRoom(record["room"] as? String)
        let legacyCategory = record["category"] as? String
        let legacyRoom = HouseholdTask.roomFromLegacyCategory(legacyCategory)
        let legacyCategorySnapshot = record["legacyCategorySnapshot"] as? String
        let legacyCategoryWasEdited = planningSchemaVersion > 0
            && legacyCategorySnapshot != nil
            && legacyCategory != legacyCategorySnapshot

        self.id = id
        self.name = name
        self.description = record["taskDescription"] as? String ?? ""
        self.room = legacyCategoryWasEdited
            ? legacyRoom
            : (planningSchemaVersion > 0 ? preferredRoom : legacyRoom)
        self.frequency = frequency
        self.estimatedMinutes = record["estimatedMinutes"] as? Int ?? 30
        self.difficulty = difficulty
        self.supplies = record["supplies"] as? [String] ?? []
        self.isActive = (record["isActive"] as? Int ?? 1) == 1
        self.lastCompleted = record["lastCompleted"] as? Date
        // `createdAt` and `scheduledOverrideDate` are local model fields that
        // are absent from the deployed production schema. Ignore any legacy
        // copies so stale Development values cannot resurrect cleared edits.
        self.createdAt = record.creationDate ?? Date()
        self.defaultAssigneeId = (record["defaultAssigneeId"] as? String).flatMap(UUID.init)
        self.isPersonal = (record["isPersonal"] as? Int ?? 0) == 1
        self.scheduledWeekdays = record["scheduledWeekdays"] as? [Int] ?? []
        self.scheduledDayOfMonth = record["scheduledDayOfMonth"] as? Int
        self.scheduledMonth = record["scheduledMonth"] as? Int
        if let data = record["checklist"] as? Data,
           let decoded = try? sharedJSONDecoder.decode([ChecklistItem].self, from: data) {
            self.checklist = decoded
        } else {
            self.checklist = []
        }
        self.scheduledOverrideDate = nil
    }
}

extension TaskCompletion {
    func toCKRecord(zoneID: CKRecordZone.ID, parentRecordID: CKRecord.ID? = nil) -> CKRecord {
        let recordID = CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
        let r = CKRecord(recordType: RecordType.completion, recordID: recordID)
        if let parentRecordID {
            r.parent = CKRecord.Reference(recordID: parentRecordID, action: .none)
        }
        r["taskId"]      = taskId.uuidString as CKRecordValue
        r["taskName"]    = taskName as CKRecordValue
        r["completedAt"] = completedAt as CKRecordValue
        r["xpEarned"]    = xpEarned as CKRecordValue
        r["streakBonus"] = streakBonus as CKRecordValue
        r["notes"]       = notes as CKRecordValue?
        r["profileId"]   = profileId?.uuidString as CKRecordValue?
        r["oneTimeDueDate"] = oneTimeDueDate as CKRecordValue?
        // Which consistency bonus this completion earned, so undo on another
        // device reverses exactly that bonus.
        if let periodBonuses, let data = try? sharedJSONEncoder.encode(periodBonuses) {
            r["periodBonuses"] = data as CKRecordValue
        }
        return r
    }

    init?(from record: CKRecord) {
        guard
            let uuidString = record.recordID.recordName.nilIfEmpty,
            let id = UUID(uuidString: uuidString),
            let taskIdString = record["taskId"] as? String,
            let taskId = UUID(uuidString: taskIdString),
            let taskName = record["taskName"] as? String,
            let completedAt = record["completedAt"] as? Date,
            let xpEarned = record["xpEarned"] as? Int,
            let streakBonus = record["streakBonus"] as? Int
        else { return nil }

        self.id = id
        self.taskId = taskId
        self.taskName = taskName
        self.completedAt = completedAt
        self.xpEarned = xpEarned
        self.streakBonus = streakBonus
        self.notes = record["notes"] as? String
        self.profileId = (record["profileId"] as? String).flatMap(UUID.init)
        self.oneTimeDueDate = record["oneTimeDueDate"] as? Date
        self.periodBonuses = (record["periodBonuses"] as? Data)
            .flatMap { try? sharedJSONDecoder.decode([String: Int].self, from: $0) }
    }
}

extension UserProfile {
    func toCKRecord(zoneID: CKRecordZone.ID, parentRecordID: CKRecord.ID? = nil) -> CKRecord {
        let recordID = CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
        let r = CKRecord(recordType: RecordType.profile, recordID: recordID)
        if let parentRecordID {
            r.parent = CKRecord.Reference(recordID: parentRecordID, action: .none)
        }
        r["name"]                  = name as CKRecordValue
        r["avatar"]                = avatar as CKRecordValue
        r["totalXP"]               = totalXP as CKRecordValue
        r["coins"]                 = coins as CKRecordValue
        r["currentStreak"]         = currentStreak as CKRecordValue
        r["longestStreak"]         = longestStreak as CKRecordValue
        r["totalTasksCompleted"]   = totalTasksCompleted as CKRecordValue
        r["joinDate"]              = joinDate as CKRecordValue
        r["lastActiveDate"]        = lastActiveDate as CKRecordValue?
        r["unlockedAchievements"]  = unlockedAchievements as CKRecordValue
        if let stateData = try? JSONEncoder().encode(avatarState) {
            r["avatarState"] = stateData as CKRecordValue
        }
        return r
    }

    init?(from record: CKRecord) {
        guard
            let uuidString = record.recordID.recordName.nilIfEmpty,
            let id = UUID(uuidString: uuidString),
            let name = record["name"] as? String
        else { return nil }

        self.id = id
        self.name = name
        self.avatar = record["avatar"] as? String ?? "person.crop.circle.fill"
        self.totalXP = record["totalXP"] as? Int ?? 0
        self.coins = record["coins"] as? Int ?? 0
        self.currentStreak = record["currentStreak"] as? Int ?? 0
        self.longestStreak = record["longestStreak"] as? Int ?? 0
        self.totalTasksCompleted = record["totalTasksCompleted"] as? Int ?? 0
        self.joinDate = record["joinDate"] as? Date ?? Date()
        self.lastActiveDate = record["lastActiveDate"] as? Date
        self.unlockedAchievements = record["unlockedAchievements"] as? [String] ?? []
        if let stateData = record["avatarState"] as? Data,
           let state = try? JSONDecoder().decode(AvatarState.self, from: stateData) {
            self.avatarState = state
        } else {
            self.avatarState = AvatarState()
        }
    }
}
