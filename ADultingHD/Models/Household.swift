import Foundation

/// A named workspace of tasks, supplies, and members. Free users get one;
/// Pro unlocks additional households and CKShare collaborator invites.
/// XP/level/streak are global across all households (only the task list
/// and supply stock are scoped).
struct Household: Identifiable, Codable {
    enum Ownership: Codable, Equatable {
        case owned
        case joined(ownerUserRecordName: String, inviterName: String?)
    }

    let id: UUID
    var name: String
    let createdAt: Date
    var members: [UserProfile]
    /// CKShare root record name; `nil` until the household is shared.
    var shareRecordName: String?
    /// CloudKit ownership and inviter identity are one value so a joined
    /// household can never exist without the owner record name needed to
    /// address its shared zone.
    private(set) var ownership: Ownership
    /// CloudKit custom zone name. The default migrated household reuses
    /// `ZoneName.household` so existing TestFlight users don't lose records
    /// (CloudKit can't rename zones).
    var zoneName: String
    /// Task ids older builds kept private here (`personalTaskIDs`,
    /// `cloudPersonalTaskIDs`, `pendingPersonalTaskReleases`). Read once on
    /// load to mark those tasks' completions personal, then dropped: it is
    /// decoded but never written. Privacy now lives on each task and
    /// completion (`isPersonal`).
    var legacyPrivateTaskIDs: Set<UUID> = []
    /// The household created at first launch, still only named by
    /// onboarding. While it is also empty and unshared, accepting an invite
    /// replaces it instead of keeping a stray household. A manual rename
    /// clears it.
    var isOnboardingBootstrap = false
    /// Members who left the share or were removed. They drop out of assignee
    /// pickers and current leaderboards; their history stays.
    var formerMemberIDs: Set<UUID> = []

    /// Members still in the household.
    var currentMembers: [UserProfile] {
        members.filter { !formerMemberIDs.contains($0.id) }
    }

    /// Turns a joined household this user lost access to into a private one
    /// they own, keeping its tasks and history. It gets a zone of its own,
    /// so sharing it later starts fresh.
    mutating func detachFromCloud() {
        ownership = .owned
        shareRecordName = nil
        zoneName = ZoneName.uniqueHousehold(for: id)
    }

    var ownerIsCurrentUser: Bool {
        if case .owned = ownership { return true }
        return false
    }

    /// Backed by a CloudKit zone: this user shared it, or joined someone
    /// else's. Only such households have anything to push to or pull from.
    var isCloudBacked: Bool { shareRecordName != nil || !ownerIsCurrentUser }

    var ownerUserRecordName: String? {
        guard case .joined(let ownerUserRecordName, _) = ownership else { return nil }
        return ownerUserRecordName
    }

    var inviterName: String? {
        get {
            guard case .joined(_, let inviterName) = ownership else { return nil }
            return inviterName
        }
        set {
            guard case .joined(let ownerUserRecordName, _) = ownership else { return }
            ownership = .joined(ownerUserRecordName: ownerUserRecordName, inviterName: newValue)
        }
    }

    private init(
        id: UUID,
        name: String,
        createdAt: Date = Date(),
        members: [UserProfile],
        shareRecordName: String? = nil,
        ownership: Ownership,
        zoneName: String
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.members = members
        self.shareRecordName = shareRecordName
        self.ownership = ownership
        self.zoneName = zoneName
    }

    /// Convenience constructor for a locally-owned household. New households
    /// get a unique CloudKit zone; the legacy zone is opt-in for migration.
    static func newLocal(
        id: UUID? = nil,
        name: String,
        members: [UserProfile],
        zoneName: String? = nil,
        isOnboardingBootstrap: Bool = false
    ) -> Household {
        let householdID = id ?? UUID()
        var household = Household(
            id: householdID,
            name: name,
            members: members,
            ownership: .owned,
            zoneName: zoneName ?? ZoneName.uniqueHousehold(for: householdID)
        )
        household.isOnboardingBootstrap = isOnboardingBootstrap
        return household
    }

    /// This household with the changes that turned `original` into `edited`,
    /// like `HouseholdTask.applyingEdit`. How it is shared is one field.
    func applyingEdit(from original: Household, to edited: Household) -> Household {
        var household = self
        if edited.name != original.name { household.name = edited.name }
        if edited.isOnboardingBootstrap != original.isOnboardingBootstrap {
            household.isOnboardingBootstrap = edited.isOnboardingBootstrap
        }
        if edited.shareRecordName != original.shareRecordName || edited.ownership != original.ownership
            || edited.zoneName != original.zoneName {
            household.shareRecordName = edited.shareRecordName
            household.ownership = edited.ownership
            household.zoneName = edited.zoneName
        }
        household.formerMemberIDs.formUnion(edited.formerMemberIDs.subtracting(original.formerMemberIDs))
        household.formerMemberIDs.subtract(original.formerMemberIDs.subtracting(edited.formerMemberIDs))
        let removed = Set(original.members.map(\.id)).subtracting(edited.members.map(\.id))
        household.members.removeAll { removed.contains($0.id) }
        let known = Dictionary(original.members.map { ($0.id, CloudMirror.fingerprint(of: $0)) }, uniquingKeysWith: { first, _ in first })
        for member in edited.members where known[member.id] != CloudMirror.fingerprint(of: member) {
            household.upsertMember(member)
        }
        return household
    }

    /// Replaces the member with `profile`'s id, or adds it. Returns true
    /// when it was added.
    @discardableResult
    mutating func upsertMember(_ profile: UserProfile) -> Bool {
        if let index = members.firstIndex(where: { $0.id == profile.id }) {
            members[index] = profile
            return false
        }
        members.append(profile)
        return true
    }

    /// The name of a household nobody has named yet.
    static let defaultName = "My Household"

    /// Convenience constructor for a household joined via a CKShare invite.
    /// `zoneName` and `ownerUserRecordName` come from the share metadata's
    /// `recordID.zoneID` and let CloudKit calls target `sharedCloudDatabase`
    /// after app restart without losing track of which shared zone backs
    /// this row.
    static func newJoined(
        id: UUID = UUID(),
        name: String,
        members: [UserProfile],
        zoneName: String,
        ownerUserRecordName: String,
        inviterName: String? = nil
    ) -> Household {
        Household(
            id: id,
            name: name,
            members: members,
            ownership: .joined(
                ownerUserRecordName: ownerUserRecordName,
                inviterName: inviterName
            ),
            zoneName: zoneName
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, createdAt, members, shareRecordName, ownership, zoneName
        case isOnboardingBootstrap, formerMemberIDs
        // Read only, into `legacyPrivateTaskIDs`.
        case personalTaskIDs, cloudPersonalTaskIDs, pendingPersonalTaskReleases
        // Schema-v3 compatibility. `ownership` is authoritative; these
        // shadow fields are dual-written so older synced clients still load.
        case ownerIsCurrentUser, ownerUserRecordName, inviterName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        members = try container.decode([UserProfile].self, forKey: .members)
        shareRecordName = try container.decodeIfPresent(String.self, forKey: .shareRecordName)
        zoneName = try container.decode(String.self, forKey: .zoneName)
        for key in [CodingKeys.personalTaskIDs, .cloudPersonalTaskIDs, .pendingPersonalTaskReleases] {
            legacyPrivateTaskIDs.formUnion(try container.decodeIfPresent(Set<UUID>.self, forKey: key) ?? [])
        }
        // Older files: the untouched bootstrap was recognized by its name.
        isOnboardingBootstrap = try container.decodeIfPresent(Bool.self, forKey: .isOnboardingBootstrap)
            ?? (name == Household.defaultName)
        formerMemberIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .formerMemberIDs) ?? []

        let legacyOwnerIsCurrentUser = try container.decodeIfPresent(Bool.self, forKey: .ownerIsCurrentUser) ?? true
        let legacyOwnerUserRecordName = try container.decodeIfPresent(String.self, forKey: .ownerUserRecordName)

        if let decodedOwnership = try container.decodeIfPresent(Ownership.self, forKey: .ownership) {
            ownership = decodedOwnership
        } else if !legacyOwnerIsCurrentUser, let legacyOwnerUserRecordName {
            ownership = .joined(
                ownerUserRecordName: legacyOwnerUserRecordName,
                inviterName: try container.decodeIfPresent(String.self, forKey: .inviterName)
            )
        } else {
            ownership = .owned
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(members, forKey: .members)
        try container.encodeIfPresent(shareRecordName, forKey: .shareRecordName)
        try container.encode(ownership, forKey: .ownership)
        try container.encode(zoneName, forKey: .zoneName)
        if isOnboardingBootstrap { try container.encode(true, forKey: .isOnboardingBootstrap) }
        if !formerMemberIDs.isEmpty { try container.encode(formerMemberIDs, forKey: .formerMemberIDs) }
        // Dual-write schema-v3 ownership keys while household indexes sync
        // through iCloud to devices that may still run an older app build.
        switch ownership {
        case .owned:
            try container.encode(true, forKey: .ownerIsCurrentUser)
        case .joined(let ownerUserRecordName, let inviterName):
            try container.encode(false, forKey: .ownerIsCurrentUser)
            try container.encode(ownerUserRecordName, forKey: .ownerUserRecordName)
            try container.encodeIfPresent(inviterName, forKey: .inviterName)
        }
    }
}

/// Top-level file (households.json) listing all known households and the active one.
struct HouseholdIndex: Codable {
    var households: [Household]
    var activeHouseholdId: UUID
    var schemaVersion: Int
    /// `orphanedPersonalTaskIDs` from older builds: private tasks of
    /// households since removed. Decoded but never written, like
    /// `Household.legacyPrivateTaskIDs`.
    private var legacyOrphanedTaskIDs: Set<UUID> = []
    /// Households the user removed. The index is how their other devices
    /// learn to erase a household's files; one merely missing from it may
    /// have been lost to a replaced index and keeps them (#99).
    private(set) var removedHouseholdIDs: Set<UUID> = []

    static let currentSchemaVersion = 5

    private enum CodingKeys: String, CodingKey {
        case households, activeHouseholdId, schemaVersion, orphanedPersonalTaskIDs, removedHouseholdIDs
    }

    init(households: [Household], activeHouseholdId: UUID, schemaVersion: Int) {
        self.households = households
        self.activeHouseholdId = activeHouseholdId
        self.schemaVersion = schemaVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        households = try container.decode([Household].self, forKey: .households)
        activeHouseholdId = try container.decode(UUID.self, forKey: .activeHouseholdId)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        legacyOrphanedTaskIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .orphanedPersonalTaskIDs) ?? []
        removedHouseholdIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .removedHouseholdIDs) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(households, forKey: .households)
        try container.encode(activeHouseholdId, forKey: .activeHouseholdId)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        // Sorted, so an unchanged index keeps the same bytes.
        if !removedHouseholdIDs.isEmpty {
            try container.encode(removedHouseholdIDs.map(\.uuidString).sorted(), forKey: .removedHouseholdIDs)
        }
    }

    /// Unlists a household and records that the user removed it.
    mutating func removeHousehold(_ id: UUID) {
        households.removeAll { $0.id == id }
        removedHouseholdIDs.insert(id)
    }

    /// Removed and not listed again: what every device erases.
    var householdIDsToErase: Set<UUID> { removedHouseholdIDs.subtracting(households.map(\.id)) }

    /// Records every household of `previous` as removed, for the index that
    /// starts over after a reset.
    mutating func recordRemoval(ofAllIn previous: HouseholdIndex) {
        removedHouseholdIDs.formUnion(previous.removedHouseholdIDs)
        removedHouseholdIDs.formUnion(previous.households.map(\.id))
    }

    mutating func recordRemoval(of ids: Set<UUID>) {
        removedHouseholdIDs.formUnion(ids)
    }

    /// Every task id an older build's index kept private, in any household
    /// or in none. Completion history used to be global, so these apply to
    /// every household's completions.
    var legacyPrivateTaskIDs: Set<UUID> {
        households.reduce(legacyOrphanedTaskIDs) { $0.union($1.legacyPrivateTaskIDs) }
    }

    /// After their completions are marked personal, nothing reads them again.
    mutating func dropLegacyPrivateTaskIDs() {
        legacyOrphanedTaskIDs = []
        for index in households.indices { households[index].legacyPrivateTaskIDs = [] }
    }

    var activeHousehold: Household? {
        households.first { $0.id == activeHouseholdId }
    }

    func taskMirror(for householdID: UUID) -> TaskMirror {
        households.first { $0.id == householdID }?.taskMirror ?? .all
    }

    /// What each listed household mirrors to iCloud.
    var taskMirrors: [UUID: TaskMirror] {
        Dictionary(households.map { ($0.id, $0.taskMirror) }, uniquingKeysWith: { first, _ in first })
    }
}

/// Which of a household's records its iCloud Documents copy carries. A
/// cloud-backed household's shared tasks, completions, and shared-task supply
/// stock reach the user's other devices through CloudKit alone, so iCloud
/// carries only what CloudKit never sees: its personal ones. Two channels with
/// different merge rules for the same records let a whole-file iCloud reload
/// undo a CloudKit pull.
enum TaskMirror: Sendable, Equatable {
    case all
    case privateOnly

    func carries(_ task: HouseholdTask) -> Bool {
        self == .all || task.isPersonal
    }

    func carries(_ completion: TaskCompletion) -> Bool {
        self == .all || completion.isPersonal
    }
}

extension Household {
    var taskMirror: TaskMirror { isCloudBacked ? .privateOnly : .all }
}

/// What this device last confirmed a shared household's CloudKit zone holds.
/// Stored locally in `CloudSyncState` so relaunches don't re-upload unchanged
/// records and offline edits stay distinguishable from the zone's copy.
struct CloudSyncBaseline: Codable, Equatable {
    /// SHA-256 hex fingerprint per task ID string, covering only the fields
    /// `HouseholdTask.toCKRecord` writes.
    var tasks: [String: String] = [:]
    var completionIDs: Set<UUID> = []
    var supplyStock: [String: SupplyStock] = [:]
    /// SHA-256 hex fingerprint of the encoded `UserProfile`.
    var profileFingerprint: String?

    init(
        tasks: [String: String] = [:],
        completionIDs: Set<UUID> = [],
        supplyStock: [String: SupplyStock] = [:],
        profileFingerprint: String? = nil
    ) {
        self.tasks = tasks
        self.completionIDs = completionIDs
        self.supplyStock = supplyStock
        self.profileFingerprint = profileFingerprint
    }

    private enum CodingKeys: String, CodingKey {
        case tasks, completionIDs, supplyStock, profileFingerprint
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tasks = try container.decodeIfPresent([String: String].self, forKey: .tasks) ?? [:]
        completionIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .completionIDs) ?? []
        supplyStock = try container.decodeIfPresent([String: SupplyStock].self, forKey: .supplyStock) ?? [:]
        profileFingerprint = try container.decodeIfPresent(String.self, forKey: .profileFingerprint)
    }
}

/// This device's CloudKit bookkeeping for one shared household. Device
/// state, so it is stored locally only (never in the synced index).
struct CloudSyncState: Codable, Equatable {
    /// Task and completion record ids this device has seen in the zone. One
    /// that later goes missing from a full fetch was deleted by someone.
    var seenRecordIDs: Set<UUID> = []
    /// Tasks deleted and completions undone here whose CloudKit records
    /// still need deleting. Kept across launches so offline deletes retry.
    var pendingDeletions: Set<UUID> = []
    /// Supply names whose `SupplyStock` records still need deleting from the
    /// shared zone (for example, after a shared task is made personal and no
    /// remaining shared task references them). Kept across launches so
    /// offline deletes retry.
    var pendingSupplyDeletions: Set<String> = []
    /// Pre-restore shared record IDs persisted before `importBackup` writes
    /// local files so a failed partial restore still deletes the original
    /// CloudKit records on retry even across an app restart.
    var pendingRestoreBaselineIDs: Set<UUID> = []
    /// Pre-restore shared supply names persisted before `importBackup` writes
    /// local files so orphaned supply stock is deleted from CloudKit on retry
    /// even across an app restart.
    var pendingRestoreBaselineSupplies: Set<String> = []
    /// Confirmed zone baseline persisted across launches. `nil` means no
    /// baseline has been recorded yet (for example, first launch after upgrade).
    var baseline: CloudSyncBaseline? = nil
    /// Set by `forgetMirror(of:)` so a full push (such as a restored backup)
    /// is not held back while `baseline` is `nil`.
    var pendingFullPush: Bool = false
    /// Shared task IDs explicitly edited while `baseline` was `nil` (for
    /// example, offline after upgrading before the first pull). Protected
    /// during the first merge until they land.
    var pendingEditTaskIDs: Set<UUID> = []
    /// Shareable supply names explicitly edited while `baseline` was `nil`.
    /// Protected during the first merge until they land.
    var pendingEditSupplyNames: Set<String> = []

    init(
        seenRecordIDs: Set<UUID> = [],
        pendingDeletions: Set<UUID> = [],
        pendingSupplyDeletions: Set<String> = [],
        pendingRestoreBaselineIDs: Set<UUID> = [],
        pendingRestoreBaselineSupplies: Set<String> = [],
        baseline: CloudSyncBaseline? = nil,
        pendingFullPush: Bool = false,
        pendingEditTaskIDs: Set<UUID> = [],
        pendingEditSupplyNames: Set<String> = []
    ) {
        self.seenRecordIDs = seenRecordIDs
        self.pendingDeletions = pendingDeletions
        self.pendingSupplyDeletions = pendingSupplyDeletions
        self.pendingRestoreBaselineIDs = pendingRestoreBaselineIDs
        self.pendingRestoreBaselineSupplies = pendingRestoreBaselineSupplies
        self.baseline = baseline
        self.pendingFullPush = pendingFullPush
        self.pendingEditTaskIDs = pendingEditTaskIDs
        self.pendingEditSupplyNames = pendingEditSupplyNames
    }

    private enum CodingKeys: String, CodingKey {
        case seenRecordIDs, pendingDeletions, pendingSupplyDeletions
        case pendingRestoreBaselineIDs, pendingRestoreBaselineSupplies
        case baseline, pendingFullPush, pendingEditTaskIDs, pendingEditSupplyNames
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seenRecordIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .seenRecordIDs) ?? []
        pendingDeletions = try container.decodeIfPresent(Set<UUID>.self, forKey: .pendingDeletions) ?? []
        pendingSupplyDeletions = try container.decodeIfPresent(Set<String>.self, forKey: .pendingSupplyDeletions) ?? []
        pendingRestoreBaselineIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .pendingRestoreBaselineIDs) ?? []
        pendingRestoreBaselineSupplies = try container.decodeIfPresent(Set<String>.self, forKey: .pendingRestoreBaselineSupplies) ?? []
        baseline = try container.decodeIfPresent(CloudSyncBaseline.self, forKey: .baseline)
        pendingFullPush = try container.decodeIfPresent(Bool.self, forKey: .pendingFullPush) ?? false
        pendingEditTaskIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .pendingEditTaskIDs) ?? []
        pendingEditSupplyNames = try container.decodeIfPresent(Set<String>.self, forKey: .pendingEditSupplyNames) ?? []
    }
}
