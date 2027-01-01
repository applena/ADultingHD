import CryptoKit
import Foundation

/// Fingerprints of the records CloudKit holds, saved in
/// `CloudSyncState.baseline`.
enum CloudMirror {
    /// Only the fields `HouseholdTask.toCKRecord` writes. Local-only fields
    /// (`createdAt`, `scheduledOverrideDate`, `templateID`, `createdBy`) are
    /// omitted so editing them never makes a task look unsent.
    /// The hash is saved in `cloud_state.json`, so changing what is encoded
    /// makes every task look unsent after an update, and this device's copies
    /// would replace housemates' edits: drop stored baselines in the same
    /// change. `CloudKitRecordTests` pins the fields and the hash.
    private struct TaskSyncFields: Encodable {
        let id: UUID
        let name: String
        let description: String
        let room: String?
        let frequency: TaskFrequency
        let estimatedMinutes: Int
        let difficulty: Difficulty
        let supplies: [String]
        let isActive: Bool
        let lastCompleted: Date?
        let defaultAssigneeId: UUID?
        let isPersonal: Bool
        let scheduledWeekdays: [Int]
        let scheduledDayOfMonth: Int?
        let scheduledMonth: Int?
        let checklist: [ChecklistItem]

        init(_ task: HouseholdTask) {
            id = task.id
            name = task.name
            description = task.description
            room = HouseholdTask.normalizedRoom(task.room)
            frequency = task.frequency
            estimatedMinutes = task.estimatedMinutes
            difficulty = task.difficulty
            supplies = task.supplies
            isActive = task.isActive
            lastCompleted = task.lastCompleted
            defaultAssigneeId = task.defaultAssigneeId
            isPersonal = task.isPersonal
            scheduledWeekdays = task.scheduledWeekdays
            scheduledDayOfMonth = task.scheduledDayOfMonth
            scheduledMonth = task.scheduledMonth
            checklist = task.checklist
        }
    }

    static func fingerprint(of data: Data) -> String {
        LowercaseHex.string(SHA256.hash(data: data))
    }

    static func fingerprint(of task: HouseholdTask) -> String? {
        (try? encoder.encode(TaskSyncFields(task))).map(fingerprint(of:))
    }

    static func fingerprint(of profile: UserProfile) -> String? {
        (try? encoder.encode(profile)).map(fingerprint(of:))
    }

    /// Uses `.iso8601` to match `TaskStore`'s on-disk date precision so
    /// relaunching from JSON never makes unchanged dates look edited.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}

private extension CloudSyncBaseline {
    /// The tasks whose synced fields differ from what the zone holds.
    /// Compares fingerprints: `HouseholdTask` equality compares ids only.
    func unsent(_ tasks: [HouseholdTask]) -> [HouseholdTask] {
        tasks.filter { task in
            guard let fingerprint = CloudMirror.fingerprint(of: task) else { return true }
            return self.tasks[task.id.uuidString] != fingerprint
        }
    }

    /// This user's shareable completions the zone doesn't hold.
    @MainActor
    func unsent(_ completions: [TaskCompletion], in householdID: UUID, by profileID: UUID) -> [TaskCompletion] {
        // Most saves add at most one completion; skip the rest up front.
        DataStore.completionsForSharing(
            completions.filter { !completionIDs.contains($0.id) }, householdID: householdID, authoredBy: profileID
        )
    }

    func unsent(_ stock: [String: SupplyStock]) -> [String: SupplyStock] {
        stock.filter { supplyStock[$0.key] != $0.value }
    }

    func isUnsent(_ profile: UserProfile) -> Bool {
        CloudMirror.fingerprint(of: profile) != profileFingerprint
    }

    mutating func record(_ tasks: [HouseholdTask]) {
        for task in tasks { self.tasks[task.id.uuidString] = CloudMirror.fingerprint(of: task) }
    }

    /// The zone no longer holds these records, or is about to delete them.
    mutating func forget(_ ids: Set<UUID>, supplies: Set<String> = []) {
        for id in ids { tasks[id.uuidString] = nil }
        completionIDs.subtract(ids)
        for supply in supplies { supplyStock[supply] = nil }
    }
}

/// Sends a shared household's local changes to CloudKit. The persisted
/// `CloudSyncState.baseline` is the only record of what the zone holds: each
/// push sends what differs from it and adds only what landed, so whatever
/// failed is still a difference the next push finds. Pushes run one at a time
/// off the workspace lock.
@MainActor
final class HouseholdSyncCoordinator {
    /// What one save has to offer CloudKit, captured with the workspace lock
    /// held.
    struct Snapshot {
        let target: Household
        /// Shared tasks; personal ones are already left out.
        var tasks: [HouseholdTask]
        var completions: [TaskCompletion]
        let profile: UserProfile
        var supplyStock: [String: SupplyStock]
    }

    /// Local tasks and supplies whose state differs from the confirmed
    /// baseline (or belongs to a pending full push after `forgetMirror`).
    struct UnsentChanges: Equatable {
        var taskIDs: Set<UUID> = []
        var supplyNames: Set<String> = []
    }

    /// A snapshot with the deletions queued before it. One queued later waits
    /// for the save that follows it: this snapshot may still hold a chore
    /// that uses the deleted supply.
    private struct Pending {
        var snapshot: Snapshot
        let deletions: Set<UUID>
        let supplyDeletions: Set<String>
        /// Pushes queued or running. The last one releases the snapshot.
        var pushes: Int
    }

    private let ckSync: CloudKitSync
    private let store: TaskStore

    /// The latest save of each household with a push queued or running; every
    /// push sends from it.
    private var latest: [UUID: Pending] = [:]
    /// Pushes run one at a time, in order, so the next tap never waits on
    /// the network.
    private var pushTail: Task<Void, Never>?
    /// Per-device CloudKit bookkeeping, loaded on first use.
    private var syncStates: [UUID: CloudSyncState] = [:]
    /// Incremented whenever the baseline is replaced or dropped, so a push
    /// that was already running records nothing.
    private var generations: [UUID: UInt64] = [:]
    /// Incremented whenever a household's sync state changes: a push or
    /// deletion landed, a pull was recorded, or the baseline was replaced.
    private var revisions: [UUID: UInt64] = [:]
    /// Households whose last push was reported as leaving something unsent.
    private var reportedUnsent: Set<UUID> = []

    /// After each push: whether any of it (or an earlier record) is still
    /// unsent for that household.
    var onPushFinished: (@MainActor (_ householdID: UUID, _ failed: Bool) -> Void)?

    init(ckSync: CloudKitSync, store: TaskStore) {
        self.ckSync = ckSync
        self.store = store
    }

    /// Queue a push of whatever in `snapshot` differs from its household's
    /// baseline when the push starts. Until a baseline exists (or
    /// `forgetMirror` enables a full push), only deletions are sent, so a
    /// first save after launch or upgrade cannot re-upload unrelated records.
    /// Does nothing until the household's sync state is loaded.
    func enqueue(_ snapshot: Snapshot) {
        let householdID = snapshot.target.id
        guard var state = syncStates[householdID] else { return }
        // A supply a shared task references again is never deleted.
        state.pendingSupplyDeletions.subtract(DataStore.sharedSupplyNames(in: snapshot.tasks))
        syncStates[householdID] = state
        latest[householdID] = Pending(
            snapshot: snapshot,
            deletions: state.pendingDeletions,
            supplyDeletions: state.pendingSupplyDeletions,
            pushes: (latest[householdID]?.pushes ?? 0) + 1
        )
        let previous = pushTail
        pushTail = Task { [weak self] in
            await previous?.value
            await self?.pushLatest(of: householdID)
        }
    }

    private func pushLatest(of householdID: UUID) async {
        guard let pending = latest[householdID], let state = syncStates[householdID] else { return }
        let snapshot = pending.snapshot
        let target = snapshot.target
        let generation = generations[householdID]

        let baseline = state.baseline ?? (state.pendingFullPush ? CloudSyncBaseline() : nil)
        let tasks = baseline?.unsent(snapshot.tasks) ?? []
        let completions = baseline?.unsent(snapshot.completions, in: householdID, by: snapshot.profile.id) ?? []
        let profile = baseline?.isUnsent(snapshot.profile) == true ? snapshot.profile : nil
        var supplyStock = baseline?.unsent(snapshot.supplyStock) ?? [:]
        let deletions = pending.deletions.intersection(state.pendingDeletions)
        var supplyDeletions = pending.supplyDeletions.intersection(state.pendingSupplyDeletions)
        let sendsAnything = !tasks.isEmpty || !completions.isEmpty || profile != nil || !supplyStock.isEmpty
            || !deletions.isEmpty || !supplyDeletions.isEmpty

        var failed = false
        var landed = CloudSyncBaseline()

        // When a chore edit is part of the same push (e.g. removing a supply
        // from it), the chore goes first, so a failed save never leaves the
        // zone referencing a supply whose stock was already erased. With no
        // chore to save, all deletions go in one request.
        let deleted = await delete(deletions, supplies: tasks.isEmpty ? supplyDeletions : [], from: target)
        guard generations[householdID] == generation else { return }
        if !deleted { failed = true }
        if !tasks.isEmpty {
            let ids = await ckSync.pushTasks(tasks, household: target)
            guard generations[householdID] == generation else { return }
            landed.record(tasks.filter { ids.contains($0.id) })
            if ids.isSuperset(of: tasks.map(\.id)) {
                // A supply shared again during the save is no longer pending.
                supplyDeletions.formIntersection(syncStates[householdID]?.pendingSupplyDeletions ?? [])
                let deleted = await delete([], supplies: supplyDeletions, from: target)
                guard generations[householdID] == generation else { return }
                if !deleted { failed = true }
            } else {
                failed = true
            }
        }
        if !completions.isEmpty {
            landed.completionIDs = await ckSync.pushCompletions(completions, household: target)
            guard generations[householdID] == generation else { return }
            if !landed.completionIDs.isSuperset(of: completions.map(\.id)) { failed = true }
        }
        if let profile {
            let saved = await ckSync.pushProfile(profile, household: target)
            guard generations[householdID] == generation else { return }
            if saved { landed.profileFingerprint = CloudMirror.fingerprint(of: profile) } else { failed = true }
        }
        // Skip any supply that became pending-deletion while this push ran, so
        // it cannot republish now-private stock.
        let pendingSupplies = syncStates[householdID]?.pendingSupplyDeletions ?? []
        supplyStock = supplyStock.filter { !pendingSupplies.contains($0.key) }
        if !supplyStock.isEmpty {
            let names = await ckSync.pushSupplyStock(supplyStock, household: target)
            guard generations[householdID] == generation else { return }
            landed.supplyStock = supplyStock.filter { names.contains($0.key) }
            if landed.supplyStock.count < supplyStock.count { failed = true }
        }

        await updateSyncState(for: householdID) { state in
            if landed != CloudSyncBaseline() { Self.record(landed, in: &state) }
            if !failed, state.baseline != nil, !Self.hasPendingDeletions(state) { state.pendingFullPush = false }
        }
        guard generations[householdID] == generation else { return }
        latest[householdID]?.pushes -= 1
        if latest[householdID]?.pushes == 0 { latest[householdID] = nil }
        guard sendsAnything || reportedUnsent.contains(householdID) else { return }
        let unsent = failed || syncStates[householdID].map(Self.hasPendingDeletions) ?? false
        if unsent { reportedUnsent.insert(householdID) } else { reportedUnsent.remove(householdID) }
        onPushFinished?(householdID, unsent)
    }

    /// Adds what a push saved to the baseline, except records queued for
    /// deletion meanwhile.
    private static func record(_ landed: CloudSyncBaseline, in state: inout CloudSyncState) {
        var landed = landed
        landed.forget(state.pendingDeletions, supplies: state.pendingSupplyDeletions)
        var baseline = state.baseline ?? CloudSyncBaseline()
        baseline.tasks.merge(landed.tasks) { _, sent in sent }
        baseline.completionIDs.formUnion(landed.completionIDs)
        baseline.profileFingerprint = landed.profileFingerprint ?? baseline.profileFingerprint
        baseline.supplyStock.merge(landed.supplyStock) { _, sent in sent }
        state.baseline = baseline
        state.pendingEditTaskIDs.subtract(landed.tasks.keys.compactMap(UUID.init(uuidString:)))
        state.pendingEditSupplyNames.subtract(landed.supplyStock.keys)
    }

    private static func hasPendingDeletions(_ state: CloudSyncState) -> Bool {
        !state.pendingDeletions.isEmpty || !state.pendingSupplyDeletions.isEmpty
    }

    /// Deletes these records in one request and forgets the ones that landed.
    /// Returns whether all of them did.
    private func delete(_ ids: Set<UUID>, supplies: Set<String>, from target: Household) async -> Bool {
        guard !ids.isEmpty || !supplies.isEmpty else { return true }
        let generation = generations[target.id]
        let deleted = await ckSync.deleteRecords(ids, supplyNames: supplies, household: target)
        guard generations[target.id] == generation else { return false }
        await updateSyncState(for: target.id) {
            $0.pendingDeletions.subtract(deleted.ids)
            $0.seenRecordIDs.subtract(deleted.ids)
            $0.pendingSupplyDeletions.subtract(deleted.supplyNames)
            $0.baseline?.forget(deleted.ids, supplies: deleted.supplyNames)
        }
        return deleted.ids == ids && deleted.supplyNames == supplies
    }

    /// Whether this household already has a persisted zone baseline.
    func hasBaseline(for householdID: UUID) async -> Bool {
        await syncState(for: householdID).baseline != nil
    }

    /// Whether this device ever received the household's shared records, so
    /// that what it holds is the whole home. Older builds kept no baseline.
    func hasReceivedZone(of householdID: UUID) async -> Bool {
        let state = await syncState(for: householdID)
        return state.baseline != nil || !state.seenRecordIDs.isEmpty
    }

    /// Record a shared task edit made while no baseline exists yet so the
    /// first pull protects the local copy instead of reverting it.
    func recordPendingTaskEdit(_ taskID: UUID, in householdID: UUID) async {
        await updateSyncState(for: householdID) { state in
            guard state.baseline == nil, !state.pendingFullPush else { return }
            state.pendingEditTaskIDs.insert(taskID)
        }
    }

    /// Record a shareable supply edit made while no baseline exists yet so the
    /// first pull protects the local level instead of reverting it.
    func recordPendingSupplyEdit(_ supply: String, in householdID: UUID) async {
        await updateSyncState(for: householdID) { state in
            guard state.baseline == nil, !state.pendingFullPush else { return }
            state.pendingEditSupplyNames.insert(supply)
        }
    }

    /// Shared tasks and shareable supplies whose local state differs from the
    /// confirmed baseline (or that were explicitly edited before the first
    /// pull, or belong to a pending full push after `forgetMirror`).
    func unsentChanges(
        for householdID: UUID,
        tasks: [HouseholdTask],
        supplyStock: [String: SupplyStock]
    ) async -> UnsentChanges {
        let state = await syncState(for: householdID)
        let sharedTasks = tasks.filter { !$0.isPersonal }
        let sharedTaskIDs = Set(sharedTasks.map(\.id))
        let shareableStock = DataStore.shareableSupplyStock(supplyStock, for: sharedTasks)
        if state.pendingFullPush, state.baseline == nil {
            return UnsentChanges(
                taskIDs: sharedTaskIDs,
                supplyNames: Set(shareableStock.keys)
            )
        }
        let explicitTasks = state.pendingEditTaskIDs.intersection(sharedTaskIDs)
        let explicitSupplies = state.pendingEditSupplyNames.intersection(shareableStock.keys)
        guard let baseline = state.baseline else {
            return UnsentChanges(taskIDs: explicitTasks, supplyNames: explicitSupplies)
        }
        return UnsentChanges(
            taskIDs: explicitTasks.union(baseline.unsent(sharedTasks).map(\.id)),
            supplyNames: explicitSupplies.union(baseline.unsent(shareableStock).keys)
        )
    }

    /// Whether anything still needs to reach the household's CloudKit zone.
    /// Completions and the profile count only once a push has failed to send
    /// everything: until then the queued one is about to.
    func hasUnsentSyncWork(
        for householdID: UUID,
        unsent: UnsentChanges,
        completions: [TaskCompletion],
        profile: UserProfile
    ) async -> Bool {
        if !unsent.taskIDs.isEmpty || !unsent.supplyNames.isEmpty { return true }
        let state = await syncState(for: householdID)
        if state.pendingFullPush || Self.hasPendingDeletions(state) { return true }
        guard reportedUnsent.contains(householdID), let baseline = state.baseline else { return false }
        return baseline.isUnsent(profile)
            || !baseline.unsent(completions, in: householdID, by: profile.id).isEmpty
    }

    /// A pull read the zone: drop what someone else deleted and record the
    /// fetched zone values, even where `CloudMerge` kept a local edit, so the
    /// edit still uploads, as does reverting it to an older value.
    /// When `authoritativeStock` is true (a complete fetch), supply entries
    /// absent from both the zone snapshot and `sharedSupplies` are removed
    /// from the baseline so later re-sharing re-uploads them without
    /// recreating deleted stock records during the pull itself.
    /// Callers hold the workspace lock with no push of this household queued
    /// or running, so no older snapshot is compared with the new baseline.
    func recordPull(
        into householdID: UUID,
        remotelyDeleted: Set<UUID>,
        tasks: [HouseholdTask],
        completionIDs: [UUID],
        supplyStock: [String: SupplyStock],
        unsent: UnsentChanges = .init(),
        authoritativeStock: Bool = false,
        sharedSupplies: Set<String> = []
    ) async {
        await updateSyncState(for: householdID) {
            var baseline = $0.baseline ?? CloudSyncBaseline()
            baseline.forget(remotelyDeleted)
            baseline.record(tasks)
            baseline.completionIDs.formUnion(completionIDs)
            if authoritativeStock {
                baseline.supplyStock = baseline.supplyStock.filter { supply, _ in
                    unsent.supplyNames.contains(supply) || sharedSupplies.contains(supply)
                }
            }
            baseline.supplyStock.merge(supplyStock) { _, fetched in fetched }
            $0.baseline = baseline
            $0.pendingEditTaskIDs.removeAll()
            $0.pendingEditSupplyNames.removeAll()
        }
    }

    /// The first share upload sent everything, so later saves send only
    /// changes.
    func recordShareSnapshot(
        of householdID: UUID,
        tasks: [HouseholdTask],
        completionIDs: [UUID],
        profile: UserProfile,
        supplyStock: [String: SupplyStock]
    ) async {
        dropPushes(of: householdID)
        var baseline = CloudSyncBaseline(
            completionIDs: Set(completionIDs),
            supplyStock: supplyStock,
            profileFingerprint: CloudMirror.fingerprint(of: profile)
        )
        baseline.record(tasks)
        await updateSyncState(for: householdID) {
            $0.baseline = baseline
            $0.pendingFullPush = false
            $0.pendingEditTaskIDs.removeAll()
            $0.pendingEditSupplyNames.removeAll()
        }
    }

    /// Clears the stored baseline. Sets `pendingFullPush` so a full upload
    /// immediately afterwards (such as restoring a backup) is not held back by
    /// the missing-baseline guard. Callers that stop sharing reset the entire
    /// `CloudSyncState` afterwards.
    func forgetMirror(of householdID: UUID) async {
        dropPushes(of: householdID)
        await updateSyncState(for: householdID) {
            $0.baseline = nil
            $0.pendingFullPush = true
            $0.pendingEditTaskIDs.removeAll()
            $0.pendingEditSupplyNames.removeAll()
        }
    }

    /// Queued pushes of this household send nothing, and one already running
    /// records nothing.
    private func dropPushes(of householdID: UUID) {
        generations[householdID, default: 0] &+= 1
        revisions[householdID, default: 0] &+= 1
        latest[householdID] = nil
        reportedUnsent.remove(householdID)
    }

    /// Drops every household's queued pushes and cached sync state.
    func resetAll() {
        for id in latest.keys { dropPushes(of: id) }
        reportedUnsent.removeAll()
        syncStates.removeAll()
    }

    /// The household was removed from this device: drop everything held for
    /// it. Unlike `forgetMirror`, saves nothing, because its directory is
    /// gone.
    func forget(householdID: UUID) {
        dropPushes(of: householdID)
        syncStates[householdID] = nil
    }

    /// Lets queued pushes land before a pull or cloud cleanup reads the zone.
    func waitForPushes() async {
        await pushTail?.value
    }

    /// Changes whenever this device learns something new about the
    /// household's zone. A zone fetched before a change may not include it:
    /// what landed no longer counts as unsent, so merging would undo it.
    func revision(of householdID: UUID) -> UInt64 {
        revisions[householdID, default: 0]
    }

    /// Whether a push of this household is queued or running. One running may
    /// have saved records that aren't in the baseline yet.
    func hasPushInProgress(for householdID: UUID) -> Bool {
        latest[householdID] != nil
    }

    func syncState(for householdID: UUID) async -> CloudSyncState {
        if let state = syncStates[householdID] { return state }
        let loaded = await store.loadCloudSyncState(for: householdID)
        if let state = syncStates[householdID] { return state }
        syncStates[householdID] = loaded
        return loaded
    }

    func updateSyncState(for householdID: UUID, _ change: (inout CloudSyncState) -> Void) async {
        var state = await syncState(for: householdID)
        let before = state
        change(&state)
        syncStates[householdID] = state
        guard state != before else { return }
        revisions[householdID, default: 0] &+= 1
        await store.saveCloudSyncState(state, for: householdID)
    }

    /// Remember to delete these records from the household's zone; the next
    /// save's push sends them, and later ones retry until they land. The
    /// baseline forgets them, so a task made shared again later is sent in
    /// full, and so does the latest snapshot, so a push still queued for an
    /// older save can't bring them back.
    func queueDeletion(of ids: Set<UUID>, in householdID: UUID) async {
        latest[householdID]?.snapshot.tasks.removeAll { ids.contains($0.id) }
        latest[householdID]?.snapshot.completions.removeAll { ids.contains($0.id) }
        await updateSyncState(for: householdID) {
            $0.pendingDeletions.formUnion(ids)
            $0.pendingEditTaskIDs.subtract(ids)
            $0.baseline?.forget(ids)
        }
    }

    /// A task made shared again before its deletion was sent: keep it.
    /// One already sent is deleted first, then saved again by a later push.
    func cancelDeletion(of id: UUID, in householdID: UUID) async {
        await updateSyncState(for: householdID) { _ = $0.pendingDeletions.remove(id) }
    }

    /// Remember to delete these supply stock records from the household's
    /// zone, as `queueDeletion` does for tasks and completions.
    func queueSupplyDeletion(of supplies: Set<String>, in householdID: UUID) async {
        guard !supplies.isEmpty else { return }
        for supply in supplies { latest[householdID]?.snapshot.supplyStock[supply] = nil }
        await updateSyncState(for: householdID) {
            $0.pendingSupplyDeletions.formUnion(supplies)
            $0.pendingEditSupplyNames.subtract(supplies)
            $0.baseline?.forget([], supplies: supplies)
        }
    }

    /// Supplies referenced by a shared task again before their deletion was
    /// sent: keep them.
    func cancelSupplyDeletion(of supplies: Set<String>, in householdID: UUID) async {
        guard !supplies.isEmpty else { return }
        await updateSyncState(for: householdID) { $0.pendingSupplyDeletions.subtract(supplies) }
    }
}
