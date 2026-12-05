import Foundation

/// What this device last sent to (or received from) a household's
/// CloudKit zone. A save uploads only what differs from it, so a tap
/// costs one small request instead of re-uploading the household.
struct CloudMirror {
    /// Encoded copies: `HouseholdTask` equality compares ids only.
    var tasks: [UUID: Data] = [:]
    var completionIDs: Set<UUID> = []
    var profileData: Data?
    var personalTaskIDs: Set<UUID>?
    var supplyStock: [String: SupplyStock] = [:]

    struct Changes {
        let tasks: [HouseholdTask]
        let pushesTasks: Bool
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
        personalTaskIDs personalIDs: Set<UUID>,
        hasPendingReleases: Bool,
        supplyStock currentStock: [String: SupplyStock] = [:]
    ) -> Changes? {
        let encoded = current.map { (task: $0, data: try? Self.encoder.encode($0)) }
        let changed = encoded.filter { $0.data == nil || tasks[$0.task.id] != $0.data }
        let changedTasks = changed.map(\.task)
        let pushesTasks = !changedTasks.isEmpty || personalTaskIDs != personalIDs || hasPendingReleases
        let newCompletions = shareableCompletions.filter { !completionIDs.contains($0.id) }
        let profileChanged = currentProfile == nil || currentProfile != profileData
        let changedStock = currentStock.filter { supplyStock[$0.key] != $0.value }
        guard pushesTasks || !newCompletions.isEmpty || profileChanged || !changedStock.isEmpty else { return nil }
        for (task, data) in changed { tasks[task.id] = data }
        personalTaskIDs = personalIDs
        completionIDs.formUnion(newCompletions.map(\.id))
        profileData = currentProfile
        supplyStock.merge(changedStock) { _, new in new }
        return Changes(
            tasks: changedTasks, pushesTasks: pushesTasks, completions: newCompletions,
            profileChanged: profileChanged, supplyStock: changedStock
        )
    }

    /// Deletes sent and not yet confirmed, so saves in between don't
    /// resend them.
    var deletionsInFlight: Set<UUID> = []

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
        /// Tasks whose completions stay on this device. Only asked for
        /// when there are unsent completions.
        let privateTaskIDs: () -> Set<UUID>
        let profile: UserProfile
        let personalTaskIDs: Set<UUID>
        let releasedTaskIDs: Set<UUID>
        let supplyStock: [String: SupplyStock]
        let cleanupHouseholds: [Household]
    }

    /// One save's CloudKit changes, sent after the workspace lock is
    /// released.
    private struct Push {
        let target: Household
        let pushesTasks: Bool
        let tasks: [HouseholdTask]
        let personalTaskIDs: Set<UUID>
        let releasedTaskIDs: Set<UUID>
        let cleanupHouseholds: [Household]
        let completions: [TaskCompletion]
        let profile: UserProfile?
        let supplyStock: [String: SupplyStock]
        let deletions: Set<UUID>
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

    /// After each push: whether any of it failed.
    var onPushFinished: (@MainActor (_ failed: Bool) -> Void)?
    /// After personal tasks were made shared again in a household's zone.
    var onReleasesSynced: (@MainActor (_ householdID: UUID, _ taskIDs: Set<UUID>) async -> Void)?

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
            shareableCompletions: unsent.isEmpty ? [] : DataStore.completionsForSharing(
                unsent, householdID: householdID, privateTaskIDs: snapshot.privateTaskIDs()
            ),
            profileData: try? CloudMirror.encoder.encode(snapshot.profile),
            personalTaskIDs: snapshot.personalTaskIDs,
            hasPendingReleases: !snapshot.releasedTaskIDs.isEmpty,
            supplyStock: snapshot.supplyStock
        )
        let deletions = (syncStates[householdID]?.pendingDeletions ?? []).subtracting(mirror.deletionsInFlight)
        guard changes != nil || !deletions.isEmpty else { return }
        mirror.deletionsInFlight.formUnion(deletions)
        mirrors[householdID] = mirror

        let push = Push(
            target: snapshot.target,
            pushesTasks: changes?.pushesTasks ?? false,
            tasks: changes?.tasks ?? [],
            personalTaskIDs: snapshot.personalTaskIDs,
            releasedTaskIDs: snapshot.releasedTaskIDs,
            cleanupHouseholds: snapshot.cleanupHouseholds,
            completions: changes?.completions ?? [],
            profile: changes?.profileChanged == true ? snapshot.profile : nil,
            supplyStock: changes?.supplyStock ?? [:],
            deletions: deletions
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
        if !push.deletions.isEmpty {
            let deleted = await ckSync.deleteRecords(push.deletions, household: push.target)
            mirrors[householdID]?.deletionsInFlight.subtract(push.deletions)
            if deleted {
                await updateSyncState(for: householdID) {
                    $0.pendingDeletions.subtract(push.deletions)
                    $0.seenRecordIDs.subtract(push.deletions)
                }
            } else {
                failed = true
            }
        }
        if push.pushesTasks {
            let synced = await ckSync.pushTasks(
                push.tasks,
                personalTaskIDs: push.personalTaskIDs,
                deletingPersonalTaskIDs: push.releasedTaskIDs,
                personalCompletionCleanupHouseholds: push.cleanupHouseholds,
                household: push.target
            )
            if !synced {
                for task in push.tasks { mirrors[householdID]?.tasks[task.id] = nil }
                mirrors[householdID]?.personalTaskIDs = nil
                failed = true
            } else if !push.releasedTaskIDs.isEmpty {
                await onReleasesSynced?(householdID, push.releasedTaskIDs)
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
        if !push.supplyStock.isEmpty,
           !(await ckSync.pushSupplyStock(push.supplyStock, household: push.target)) {
            for supply in push.supplyStock.keys { mirrors[householdID]?.supplyStock[supply] = nil }
            failed = true
        }
        onPushFinished?(failed)
    }

    /// A pull read the zone: drop what someone else deleted and record what
    /// it holds, so only real local changes are pushed later.
    func recordPull(
        into householdID: UUID,
        remotelyDeleted: Set<UUID>,
        tasks: [HouseholdTask],
        completionIDs: [UUID],
        personalTaskIDs: Set<UUID>,
        supplyStock: [String: SupplyStock]
    ) {
        var mirror = mirrors[householdID] ?? CloudMirror()
        for id in remotelyDeleted { mirror.tasks[id] = nil }
        mirror.completionIDs.subtract(remotelyDeleted)
        mirror.seed(tasks: tasks, completionIDs: completionIDs)
        if mirror.personalTaskIDs == nil { mirror.personalTaskIDs = personalTaskIDs }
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
        personalTaskIDs: Set<UUID>,
        supplyStock: [String: SupplyStock]
    ) {
        var mirror = CloudMirror()
        mirror.seed(tasks: tasks, completionIDs: completionIDs)
        mirror.profileData = try? CloudMirror.encoder.encode(profile)
        mirror.supplyStock = supplyStock
        mirror.personalTaskIDs = personalTaskIDs
        mirrors[householdID] = mirror
    }

    /// The household stopped sharing; a later share starts fresh.
    func forgetMirror(of householdID: UUID) {
        mirrors[householdID] = nil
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

    /// Remember to delete this record from the household's zone; the next
    /// push sends it, and retries until it lands.
    func queueDeletion(of id: UUID, in householdID: UUID) async {
        await updateSyncState(for: householdID) { $0.pendingDeletions.insert(id) }
    }
}
