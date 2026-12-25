import Foundation

/// What this device last sent to (or received from) a household's
/// CloudKit zone. A save uploads only what differs from it, so a tap
/// costs one small request instead of re-uploading the household.
struct CloudMirror {
    /// Encoded copies: `HouseholdTask` equality compares ids only.
    var tasks: [UUID: Data] = [:]
    var completionIDs: Set<UUID> = []
    var profileData: Data?
    var supplyStock: [String: SupplyStock] = [:]

    struct Changes {
        let tasks: [HouseholdTask]
        let completions: [TaskCompletion]
        let profileChanged: Bool
        let supplyStock: [String: SupplyStock]
    }

    /// What differs from the mirror, or nil when nothing does. Marks
    /// the returned changes as sent.
    mutating func takeChanges(
        tasks current: [HouseholdTask],
        shareableCompletions: [TaskCompletion],
        profileData currentProfile: Data?,
        supplyStock currentStock: [String: SupplyStock] = [:]
    ) -> Changes? {
        let encoded = current.map { (task: $0, data: try? Self.encoder.encode($0)) }
        let changed = encoded.filter { $0.data == nil || tasks[$0.task.id] != $0.data }
        let changedTasks = changed.map(\.task)
        let newCompletions = shareableCompletions.filter { !completionIDs.contains($0.id) }
        let profileChanged = currentProfile == nil || currentProfile != profileData
        let changedStock = currentStock.filter { supplyStock[$0.key] != $0.value }
        guard !changedTasks.isEmpty || !newCompletions.isEmpty || profileChanged || !changedStock.isEmpty else { return nil }
        for (task, data) in changed { tasks[task.id] = data }
        completionIDs.formUnion(newCompletions.map(\.id))
        profileData = currentProfile
        supplyStock.merge(changedStock) { _, new in new }
        return Changes(
            tasks: changedTasks, completions: newCompletions,
            profileChanged: profileChanged, supplyStock: changedStock
        )
    }

    /// Deletes sent and not yet confirmed, so saves in between don't
    /// resend them. Supply deletions track a revision so a newer deletion
    /// queued while an older one is in flight is neither suppressed nor
    /// cleared by the older completion.
    var deletionsInFlight: Set<UUID> = []
    var supplyDeletionRevisions: [String: UInt64] = [:]
    var supplyDeletionsInFlight: [String: UInt64] = [:]

    /// The zone no longer holds these records.
    mutating func forget(_ ids: Set<UUID>) {
        for id in ids { tasks[id] = nil }
        completionIDs.subtract(ids)
    }

    /// The zone no longer holds these supply stock records.
    mutating func forgetSupplies(_ supplies: Set<String>) {
        for supply in supplies { supplyStock[supply] = nil }
    }

    /// Record what the zone is known to hold.
    mutating func seed(tasks synced: [HouseholdTask], completionIDs ids: [UUID]) {
        for task in synced { tasks[task.id] = try? Self.encoder.encode(task) }
        completionIDs.formUnion(ids)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()
}

/// Sends a shared household's local changes to CloudKit. It keeps a mirror
/// of what each zone holds so a save uploads only what changed, runs pushes
/// one at a time off the workspace lock, and keeps the per-device record
/// bookkeeping (`CloudSyncState`) that deletions and pulls rely on.
@MainActor
final class HouseholdSyncCoordinator {
    /// What one save has to offer CloudKit, captured with the workspace lock
    /// held.
    struct Snapshot {
        let target: Household
        /// Shared tasks; personal ones are already left out.
        let tasks: [HouseholdTask]
        let completions: [TaskCompletion]
        let profile: UserProfile
        let supplyStock: [String: SupplyStock]
    }

    /// One save's CloudKit changes, sent after the workspace lock is
    /// released.
    private struct Push {
        let target: Household
        let tasks: [HouseholdTask]
        let completions: [TaskCompletion]
        let profile: UserProfile?
        let supplyStock: [String: SupplyStock]
        let deletions: Set<UUID>
        let supplyDeletions: [String: UInt64]
    }

    private let ckSync: CloudKitSync
    private let store: TaskStore

    /// What each household's zone is known to hold.
    private var mirrors: [UUID: CloudMirror] = [:]
    /// Pushes run one at a time, in order, so the next tap never waits on
    /// the network.
    private var pushTail: Task<Void, Never>?
    /// Per-device CloudKit bookkeeping, loaded on first use.
    private var syncStates: [UUID: CloudSyncState] = [:]
    /// Monotonic revision for supply-deletion intents so rapid
    /// personal → shared → personal toggles never drop a newer deletion.
    private var nextSupplyDeletionRevision: UInt64 = 0

    /// After each push: whether any of it failed.
    var onPushFinished: (@MainActor (_ failed: Bool) -> Void)?

    init(ckSync: CloudKitSync, store: TaskStore) {
        self.ckSync = ckSync
        self.store = store
    }

    /// Queue whatever in `snapshot` differs from its household's mirror.
    /// The mirror is updated up front so overlapping saves don't resend the
    /// same records; a failed push clears its entries so the next save or
    /// foreground retries them.
    func enqueue(_ snapshot: Snapshot) {
        let householdID = snapshot.target.id
        var mirror = mirrors[householdID] ?? CloudMirror()
        // Most saves add at most one completion; skip the rest up front.
        let unsent = snapshot.completions.filter { !mirror.completionIDs.contains($0.id) }
        let changes = mirror.takeChanges(
            tasks: snapshot.tasks,
            shareableCompletions: DataStore.completionsForSharing(
                unsent, householdID: householdID, authoredBy: snapshot.profile.id
            ),
            profileData: try? CloudMirror.encoder.encode(snapshot.profile),
            supplyStock: snapshot.supplyStock
        )
        let deletions = (syncStates[householdID]?.pendingDeletions ?? []).subtracting(mirror.deletionsInFlight)
        // Reconcile pending supply deletions against currently shared task
        // references so a supply re-referenced by any shared task is never deleted.
        let sharedSupplies = DataStore.sharedSupplyNames(in: snapshot.tasks)
        let pendingSupplyDeletions = (syncStates[householdID]?.pendingSupplyDeletions ?? [])
            .subtracting(sharedSupplies)
        if let stored = syncStates[householdID]?.pendingSupplyDeletions, stored != pendingSupplyDeletions {
            let reconciled = stored.subtracting(pendingSupplyDeletions)
            for supply in reconciled {
                nextSupplyDeletionRevision &+= 1
                mirror.supplyDeletionRevisions[supply] = nextSupplyDeletionRevision
            }
            syncStates[householdID]?.pendingSupplyDeletions = pendingSupplyDeletions
        }
        var supplyDeletions: [String: UInt64] = [:]
        for supply in pendingSupplyDeletions {
            let revision = mirror.supplyDeletionRevisions[supply] ?? 0
            if mirror.supplyDeletionsInFlight[supply] != revision {
                supplyDeletions[supply] = revision
                mirror.supplyDeletionsInFlight[supply] = revision
            }
        }
        guard changes != nil || !deletions.isEmpty || !supplyDeletions.isEmpty else { return }
        mirror.deletionsInFlight.formUnion(deletions)
        mirrors[householdID] = mirror

        let push = Push(
            target: snapshot.target,
            tasks: changes?.tasks ?? [],
            completions: changes?.completions ?? [],
            profile: changes?.profileChanged == true ? snapshot.profile : nil,
            supplyStock: changes?.supplyStock ?? [:],
            deletions: deletions,
            supplyDeletions: supplyDeletions
        )
        let previous = pushTail
        pushTail = Task { [weak self] in
            await previous?.value
            await self?.perform(push)
        }
    }

    private func perform(_ push: Push) async {
        let householdID = push.target.id
        var failed = false
        let currentPendingSupplies = syncStates[householdID]?.pendingSupplyDeletions ?? []
        let activeSupplyDeletions = push.supplyDeletions.filter { supply, revision in
            currentPendingSupplies.contains(supply)
                && (mirrors[householdID]?.supplyDeletionRevisions[supply] ?? 0) == revision
        }
        for (supply, revision) in push.supplyDeletions
            where activeSupplyDeletions[supply] == nil && mirrors[householdID]?.supplyDeletionsInFlight[supply] == revision {
            mirrors[householdID]?.supplyDeletionsInFlight[supply] = nil
        }
        // When task edits are part of the same push (e.g. removing a supply
        // from a shared task), save the tasks first so a failed task update
        // never leaves the zone referencing a supply whose stock was already
        // erased. When no task saves are pending, batch all deletes together.
        let batchSupplyDeletesWithRecordDeletes = push.tasks.isEmpty
        if !push.deletions.isEmpty || (batchSupplyDeletesWithRecordDeletes && !activeSupplyDeletions.isEmpty) {
            let supplyBatch = batchSupplyDeletesWithRecordDeletes ? activeSupplyDeletions : [:]
            let deleted = await ckSync.deleteRecords(
                push.deletions,
                supplyNames: Set(supplyBatch.keys),
                household: push.target
            )
            mirrors[householdID]?.deletionsInFlight.subtract(push.deletions)
            clearInFlightSupplyDeletions(supplyBatch, in: householdID)
            if deleted {
                await finishSupplyDeletions(supplyBatch, recordDeletions: push.deletions, in: householdID)
            } else {
                failed = true
            }
        }
        var tasksSucceeded = true
        if !push.tasks.isEmpty, !(await ckSync.pushTasks(push.tasks, household: push.target)) {
            for task in push.tasks { mirrors[householdID]?.tasks[task.id] = nil }
            tasksSucceeded = false
            failed = true
        }
        if !batchSupplyDeletesWithRecordDeletes && !activeSupplyDeletions.isEmpty {
            if tasksSucceeded {
                // Revalidate intents and revisions after the awaited task save
                // so a supply re-added while the task save was in flight is
                // not deleted from CloudKit.
                let deferredPendingSupplies = syncStates[householdID]?.pendingSupplyDeletions ?? []
                let deferredSupplyDeletions = activeSupplyDeletions.filter { supply, revision in
                    deferredPendingSupplies.contains(supply)
                        && (mirrors[householdID]?.supplyDeletionRevisions[supply] ?? 0) == revision
                }
                let cancelledDuringTaskSave = activeSupplyDeletions.filter { deferredSupplyDeletions[$0.key] == nil }
                clearInFlightSupplyDeletions(cancelledDuringTaskSave, in: householdID)
                if !deferredSupplyDeletions.isEmpty {
                    let deleted = await ckSync.deleteRecords(
                        [],
                        supplyNames: Set(deferredSupplyDeletions.keys),
                        household: push.target
                    )
                    clearInFlightSupplyDeletions(deferredSupplyDeletions, in: householdID)
                    if deleted {
                        await finishSupplyDeletions(deferredSupplyDeletions, recordDeletions: [], in: householdID)
                    } else {
                        failed = true
                    }
                }
            } else {
                clearInFlightSupplyDeletions(activeSupplyDeletions, in: householdID)
            }
        }
        if !push.completions.isEmpty,
           !(await ckSync.pushCompletions(push.completions, household: push.target)) {
            mirrors[householdID]?.completionIDs.subtract(push.completions.map(\.id))
            failed = true
        }
        if let profile = push.profile,
           !(await ckSync.pushProfile(profile, household: push.target)) {
            mirrors[householdID]?.profileData = nil
            failed = true
        }
        // Skip any supply that became pending-deletion while this push was queued
        // so an intervening save cannot republish now-private stock.
        let pendingSupplies = syncStates[householdID]?.pendingSupplyDeletions ?? []
        let supplyStockToPush = push.supplyStock.filter { !pendingSupplies.contains($0.key) }
        if !supplyStockToPush.isEmpty,
           !(await ckSync.pushSupplyStock(supplyStockToPush, household: push.target)) {
            for supply in supplyStockToPush.keys { mirrors[householdID]?.supplyStock[supply] = nil }
            failed = true
        }
        onPushFinished?(failed)
    }

    private func clearInFlightSupplyDeletions(_ batch: [String: UInt64], in householdID: UUID) {
        for (supply, revision) in batch
            where mirrors[householdID]?.supplyDeletionsInFlight[supply] == revision {
            mirrors[householdID]?.supplyDeletionsInFlight[supply] = nil
        }
    }

    private func finishSupplyDeletions(
        _ batch: [String: UInt64],
        recordDeletions: Set<UUID>,
        in householdID: UUID
    ) async {
        let completedSupplyDeletions = Set(batch.compactMap { supply, revision in
            (mirrors[householdID]?.supplyDeletionRevisions[supply] ?? 0) == revision ? supply : nil
        })
        // If a supply became shared again while its deletion was in flight,
        // forget it from the mirror so a subsequent save can restore it.
        let cancelledWhileInFlight = Set(batch.keys).subtracting(completedSupplyDeletions)
        if !cancelledWhileInFlight.isEmpty {
            mirrors[householdID]?.forgetSupplies(cancelledWhileInFlight)
        }
        // Missing only once forgotten: don't bring its state back.
        guard syncStates[householdID] != nil else { return }
        await updateSyncState(for: householdID) {
            $0.pendingDeletions.subtract(recordDeletions)
            $0.seenRecordIDs.subtract(recordDeletions)
            $0.pendingSupplyDeletions.subtract(completedSupplyDeletions)
        }
    }

    /// A pull read the zone: drop what someone else deleted and record what
    /// it holds, so only real local changes are pushed later.
    func recordPull(
        into householdID: UUID,
        remotelyDeleted: Set<UUID>,
        tasks: [HouseholdTask],
        completionIDs: [UUID],
        supplyStock: [String: SupplyStock]
    ) {
        var mirror = mirrors[householdID] ?? CloudMirror()
        mirror.forget(remotelyDeleted)
        mirror.seed(tasks: tasks, completionIDs: completionIDs)
        mirror.supplyStock.merge(supplyStock) { _, remote in remote }
        mirrors[householdID] = mirror
    }

    /// The first share upload sent everything, so later saves send only
    /// changes.
    func recordShareSnapshot(
        of householdID: UUID,
        tasks: [HouseholdTask],
        completionIDs: [UUID],
        profile: UserProfile,
        supplyStock: [String: SupplyStock]
    ) {
        var mirror = CloudMirror()
        mirror.seed(tasks: tasks, completionIDs: completionIDs)
        mirror.profileData = try? CloudMirror.encoder.encode(profile)
        mirror.supplyStock = supplyStock
        mirrors[householdID] = mirror
    }

    /// The household stopped sharing; a later share starts fresh.
    func forgetMirror(of householdID: UUID) {
        mirrors[householdID] = nil
    }

    /// The household was removed from this device: drop everything held for
    /// it. Pushes already queued still send, but record nothing.
    func forget(householdID: UUID) {
        forgetMirror(of: householdID)
        syncStates[householdID] = nil
    }

    /// Lets queued pushes land before a pull or cloud cleanup reads the zone.
    func waitForPushes() async {
        await pushTail?.value
    }

    func syncState(for householdID: UUID) async -> CloudSyncState {
        if let state = syncStates[householdID] { return state }
        let state = await store.loadCloudSyncState(for: householdID)
        syncStates[householdID] = state
        return state
    }

    func updateSyncState(for householdID: UUID, _ change: (inout CloudSyncState) -> Void) async {
        var state = await syncState(for: householdID)
        let before = state
        change(&state)
        syncStates[householdID] = state
        if state != before { await store.saveCloudSyncState(state, for: householdID) }
    }

    /// Remember to delete these records from the household's zone; the next
    /// push sends them, and retries until they land. The mirror forgets
    /// them, so a task made shared again later is sent in full.
    func queueDeletion(of ids: Set<UUID>, in householdID: UUID) async {
        mirrors[householdID]?.forget(ids)
        await updateSyncState(for: householdID) { $0.pendingDeletions.formUnion(ids) }
    }

    /// A task made shared again before its deletion was sent: keep it.
    /// One already sent is deleted first, then saved again by a later push.
    func cancelDeletion(of id: UUID, in householdID: UUID) async {
        await updateSyncState(for: householdID) { _ = $0.pendingDeletions.remove(id) }
    }

    /// Remember to delete these supply stock records from the household's
    /// zone; the next push sends them, and retries until they land. The
    /// mirror forgets them, so a supply referenced by a shared task again
    /// later is sent in full.
    func queueSupplyDeletion(of supplies: Set<String>, in householdID: UUID) async {
        guard !supplies.isEmpty else { return }
        var mirror = mirrors[householdID] ?? CloudMirror()
        mirror.forgetSupplies(supplies)
        for supply in supplies {
            nextSupplyDeletionRevision &+= 1
            mirror.supplyDeletionRevisions[supply] = nextSupplyDeletionRevision
        }
        mirrors[householdID] = mirror
        await updateSyncState(for: householdID) { $0.pendingSupplyDeletions.formUnion(supplies) }
    }

    /// Supplies referenced by a shared task again before their deletion was
    /// sent: keep them.
    func cancelSupplyDeletion(of supplies: Set<String>, in householdID: UUID) async {
        guard !supplies.isEmpty else { return }
        if var mirror = mirrors[householdID] {
            for supply in supplies {
                nextSupplyDeletionRevision &+= 1
                mirror.supplyDeletionRevisions[supply] = nextSupplyDeletionRevision
            }
            mirrors[householdID] = mirror
        }
        await updateSyncState(for: householdID) { $0.pendingSupplyDeletions.subtract(supplies) }
    }
}
