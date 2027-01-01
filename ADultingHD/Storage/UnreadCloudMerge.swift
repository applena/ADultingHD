import Foundation

/// Joins what this device saved while it couldn't read a file's iCloud copy
/// with that copy, once it can. Pure: `TaskStore` does the reading and writing.
///
/// `base` is what this device held before its first such save (empty on a new
/// device), so a record missing from `mine` was deleted here, and one that
/// differs from `base` was edited here. iCloud's copy wins everything else.
enum UnreadCloudMerge {
    struct Base<Value> {
        let value: Value
        /// The base came from iCloud. Only then does something missing there
        /// count as deleted elsewhere, rather than as never uploaded.
        let wasSynced: Bool
    }

    /// `combine` settles a record both sides hold and this device edited.
    static func records<Record: Encodable & Identifiable>(
        base: Base<[Record]>, mine: [Record], cloud: [Record],
        combine: (_ original: Record, _ mine: Record, _ cloud: Record) -> Record = { _, mine, _ in mine }
    ) -> [Record] {
        let originals = Dictionary(base.value.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let mineByID = Dictionary(mine.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let cloudIDs = Set(cloud.map(\.id))
        let kept = cloud.compactMap { theirs -> Record? in
            guard let original = originals[theirs.id] else { return theirs }
            guard let edited = mineByID[theirs.id] else { return nil }
            return isSame(original, edited) ? theirs : combine(original, edited, theirs)
        }
        let added = mine.filter { record in
            guard !cloudIDs.contains(record.id) else { return false }
            guard base.wasSynced, let original = originals[record.id] else { return true }
            return !isSame(original, record)
        }
        return kept + added
    }

    static func task(original: HouseholdTask, mine: HouseholdTask, cloud: HouseholdTask) -> HouseholdTask {
        var task = cloud.applyingEdit(from: original, to: mine)
        // `applyingEdit` leaves these out: a form never edits them.
        if mine.createdAt != original.createdAt { task.createdAt = mine.createdAt }
        if mine.lastCompleted != original.lastCompleted {
            task.lastCompleted = cloud.lastCompleted == original.lastCompleted
                ? mine.lastCompleted
                : [mine.lastCompleted, cloud.lastCompleted].compactMap { $0 }.max()
        }
        return task
    }

    static func supplyStock(
        base: Base<[String: SupplyStock]>, mine: [String: SupplyStock], cloud: [String: SupplyStock]
    ) -> [String: SupplyStock] {
        var merged = cloud
        for (supply, original) in base.value where mine[supply] != original { merged[supply] = mine[supply] }
        for (supply, level) in mine where cloud[supply] == nil {
            if base.wasSynced, base.value[supply] == level { continue }
            merged[supply] = level
        }
        return merged
    }

    /// A profile made up on this device while the user's own was still
    /// missing gives way. The same user's profile is one value: if both
    /// sides changed it, the one with more XP wins.
    static func profile(base: UserProfile?, mine: UserProfile, cloud: UserProfile) -> UserProfile {
        guard mine.id == cloud.id else { return cloud }
        if let base, isSame(base, mine) { return cloud }
        if let base, isSame(base, cloud) { return mine }
        return mine.totalXP >= cloud.totalXP ? mine : cloud
    }

    static func index(base: Base<HouseholdIndex?>, mine: HouseholdIndex, cloud: HouseholdIndex) -> HouseholdIndex {
        var merged = cloud
        merged.households = records(
            base: Base(value: base.value?.households ?? [], wasSynced: base.wasSynced),
            mine: mine.households.filter { !cloud.householdIDsToErase.contains($0.id) },
            cloud: cloud.households.filter { !mine.householdIDsToErase.contains($0.id) },
            combine: household
        )
        guard !merged.households.isEmpty else { return mine }
        merged.recordRemoval(of: mine.removedHouseholdIDs)
        if merged.households.contains(where: { $0.id == mine.activeHouseholdId }) {
            merged.activeHouseholdId = mine.activeHouseholdId
        } else if merged.activeHousehold == nil {
            merged.activeHouseholdId = merged.households[0].id
        }
        return merged
    }

    /// Every save refreshes this user's row in the open home, so a change to
    /// the members alone must not undo a rename or share made elsewhere.
    private static func household(original: Household, mine: Household, cloud: Household) -> Household {
        var exceptMembers = mine
        exceptMembers.members = original.members
        guard isSame(exceptMembers, original) else { return mine }
        var merged = cloud
        let originals = Dictionary(original.members.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for member in mine.members where originals[member.id].map({ !isSame($0, member) }) ?? true {
            merged.upsertMember(member)
        }
        return merged
    }

    /// Compared as saved, so a date rounded by a save is no change.
    private static func isSame<Value: Encodable>(_ first: Value, _ second: Value) -> Bool {
        guard let data = try? CloudMirror.encoder.encode(first) else { return false }
        return data == (try? CloudMirror.encoder.encode(second))
    }
}
