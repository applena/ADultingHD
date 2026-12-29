import CryptoKit
import Foundation

/// What this device last sent to (or received from) a household's
/// CloudKit zone. A save uploads only what differs from it, so a tap
/// costs one small request instead of re-uploading the household.
struct CloudMirror {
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

    /// SHA-256 hex fingerprints: `HouseholdTask` equality compares ids only.
    var tasks: [UUID: String] = [:]
    var completionIDs: Set<UUID> = []
    var profileFingerprint: String?
    var supplyStock: [String: SupplyStock] = [:]
    /// Monotonic ownership revisions for optimistic mirror entries so a failed
    /// older push never rolls back a newer queued edit that reused the same value.
    private var nextRevision: UInt64 = 0
    var taskRevisions: [UUID: UInt64] = [:]
    var profileRevision: UInt64 = 0
    var supplyRevisions: [String: UInt64] = [:]

    init() {}

    init(baseline: CloudSyncBaseline) {
        tasks = Dictionary(
            uniqueKeysWithValues: baseline.tasks.compactMap { key, fingerprint in
                UUID(uuidString: key).map { ($0, fingerprint) }
            }
        )
        completionIDs = baseline.completionIDs
        profileFingerprint = baseline.profileFingerprint
        supplyStock = baseline.supplyStock
    }

    var asBaseline: CloudSyncBaseline {
        CloudSyncBaseline(
            tasks: Dictionary(uniqueKeysWithValues: tasks.map { ($0.key.uuidString, $0.value) }),
            completionIDs: completionIDs,
            supplyStock: supplyStock,
            profileFingerprint: profileFingerprint
        )
    }

    struct Changes {
        let tasks: [HouseholdTask]
        let completions: [TaskCompletion]
        let profileChanged: Bool
        let supplyStock: [String: SupplyStock]
        let taskRevisions: [UUID: UInt64]
        let profileRevision: UInt64?
        let supplyRevisions: [String: UInt64]
    }

    private mutating func bumpRevision() -> UInt64 {
        nextRevision &+= 1
        return nextRevision
    }

    /// What differs from the mirror, or nil when nothing does. Marks
    /// the returned changes as in flight so overlapping saves skip them.
    mutating func takeChanges(
        tasks current: [HouseholdTask],
        shareableCompletions: [TaskCompletion],
        profileFingerprint currentProfile: String?,
        supplyStock currentStock: [String: SupplyStock] = [:]
    ) -> Changes? {
        let fingerprinted = current.map { (task: $0, fingerprint: Self.fingerprint(of: $0)) }
        let changed = fingerprinted.filter { $0.fingerprint == nil || tasks[$0.task.id] != $0.fingerprint }
        let changedTasks = changed.map(\.task)
        let newCompletions = shareableCompletions.filter { !completionIDs.contains($0.id) }
        let profileChanged = currentProfile == nil || currentProfile != profileFingerprint
        let changedStock = currentStock.filter { supplyStock[$0.key] != $0.value }
        guard !changedTasks.isEmpty || !newCompletions.isEmpty || profileChanged || !changedStock.isEmpty else { return nil }
        var takenTaskRevisions: [UUID: UInt64] = [:]
        for (task, fingerprint) in changed {
            tasks[task.id] = fingerprint
            let rev = bumpRevision()
            taskRevisions[task.id] = rev
            takenTaskRevisions[task.id] = rev
        }
        completionIDs.formUnion(newCompletions.map(\.id))
        var takenProfileRevision: UInt64?
        if profileChanged {
            profileFingerprint = currentProfile
            let rev = bumpRevision()
            profileRevision = rev
            takenProfileRevision = rev
        }
        var takenSupplyRevisions: [String: UInt64] = [:]
        for (supply, level) in changedStock {
            supplyStock[supply] = level
            let rev = bumpRevision()
            supplyRevisions[supply] = rev
            takenSupplyRevisions[supply] = rev
        }
        return Changes(
            tasks: changedTasks, completions: newCompletions,
            profileChanged: profileChanged, supplyStock: changedStock,
            taskRevisions: takenTaskRevisions,
            profileRevision: takenProfileRevision,
            supplyRevisions: takenSupplyRevisions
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
        for id in ids {
            tasks[id] = nil
            taskRevisions[id] = bumpRevision()
        }
        completionIDs.subtract(ids)
    }

    /// The zone no longer holds these supply stock records.
    mutating func forgetSupplies(_ supplies: Set<String>) {
        for supply in supplies {
            supplyStock[supply] = nil
            supplyRevisions[supply] = bumpRevision()
        }
    }

    /// Record what the zone is known to hold.
    mutating func seed(tasks synced: [HouseholdTask], completionIDs ids: [UUID]) {
        for task in synced {
            tasks[task.id] = Self.fingerprint(of: task)
            taskRevisions[task.id] = bumpRevision()
        }
        completionIDs.formUnion(ids)
    }

    mutating func seedSupplies(_ stock: [String: SupplyStock]) {
        for (supply, level) in stock {
            supplyStock[supply] = level
            supplyRevisions[supply] = bumpRevision()
        }
    }

    static func fingerprint(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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

/// Sends a shared household's local changes to CloudKit. It keeps an in-flight
/// mirror initialized from the persisted `CloudSyncState.baseline` so a save
/// uploads only what changed, runs pushes one at a time off the workspace lock,
/// and keeps the per-device record bookkeeping (`CloudSyncState`) that
/// deletions, pulls, and offline retries rely on.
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

    /// Local tasks and supplies whose state differs from the confirmed
    /// baseline (or belongs to a pending full push after `forgetMirror`).
    struct UnsentChanges: Equatable {
        var taskIDs: Set<UUID> = []
        var supplyNames: Set<String> = []
    }

    private struct Unconfirmed {
        var taskIDs: Set<UUID> = []
        var completionIDs: Set<UUID> = []
        var supplyNames: Set<String> = []
        var profileFailed = false

        var isEmpty: Bool {
            taskIDs.isEmpty && completionIDs.isEmpty && supplyNames.isEmpty && !profileFailed
        }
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
        let taskRevisions: [UUID: UInt64]
        let profileRevision: UInt64?
        let supplyRevisions: [String: UInt64]
        let generation: UInt64
        let enqueueRevision: UInt64
        let clearsFullPushWhenIdle: Bool
    }

    private let ckSync: CloudKitSync
    private let store: TaskStore

    /// In-flight mirror per household, seeded from `CloudSyncState.baseline`.
    private var mirrors: [UUID: CloudMirror] = [:]
    /// Pushes run one at a time, in order, so the next tap never waits on
    /// the network.
    private var pushTail: Task<Void, Never>?
    /// Per-device CloudKit bookkeeping, loaded on first use.
    private var syncStates: [UUID: CloudSyncState] = [:]
    /// Records whose push failed and has not yet succeeded or reverted to baseline.
    private var unconfirmed: [UUID: Unconfirmed] = [:]
    /// Incremented whenever the mirror is reset so stale in-flight pushes
    /// cannot overwrite a forgotten or freshly snapshotted baseline.
    private var baselineGenerations: [UUID: UInt64] = [:]
    /// Incremented on every enqueued push so deletion-only completion only
    /// clears `pendingFullPush` when no newer push was queued after it.
    private var enqueueRevisions: [UUID: UInt64] = [:]
    /// Monotonic revision for supply-deletion intents so rapid
    /// personal → shared → personal toggles never drop a newer deletion.
    private var nextSupplyDeletionRevision: UInt64 = 0

    /// After each push: whether any of it (or an earlier record) is still
    /// unsent for that household.
    var onPushFinished: (@MainActor (_ householdID: UUID, _ failed: Bool) -> Void)?

    #if DEBUG
    var onBeforeIdleStateSave: (@MainActor () async -> Void)?
    #endif

    init(ckSync: CloudKitSync, store: TaskStore) {
        self.ckSync = ckSync
        self.store = store
    }

    /// Queue whatever in `snapshot` differs from its household's mirror.
    /// Until a baseline exists (or `forgetMirror` enables a full push), only
    /// deletions are queued so a first save after launch or upgrade cannot
    /// re-upload unrelated records.
    /// The in-flight mirror is updated up front so overlapping saves don't
    /// resend the same records; the persisted baseline updates only when a
    /// push lands, and a failed push reverts the in-flight entry to baseline
    /// so the next save or pull retries it.
    func enqueue(_ snapshot: Snapshot) {
        let householdID = snapshot.target.id
        let state = syncStates[householdID]
        let baseline = state?.baseline
        let hasBaseline = baseline != nil || state?.pendingFullPush == true
        var mirror = mirrors[householdID] ?? baseline.map(CloudMirror.init(baseline:)) ?? CloudMirror()
        let profileFingerprint = CloudMirror.fingerprint(of: snapshot.profile)

        let hadUnconfirmed = !(unconfirmed[householdID]?.isEmpty ?? true)
        var changes: CloudMirror.Changes?
        if hasBaseline {
            reconcileUnconfirmed(
                for: householdID,
                snapshot: snapshot,
                profileFingerprint: profileFingerprint,
                baseline: baseline
            )
            // Most saves add at most one completion; skip the rest up front.
            let unsent = snapshot.completions.filter { !mirror.completionIDs.contains($0.id) }
            changes = mirror.takeChanges(
                tasks: snapshot.tasks,
                shareableCompletions: DataStore.completionsForSharing(
                    unsent, householdID: householdID, authoredBy: snapshot.profile.id
                ),
                profileFingerprint: profileFingerprint,
                supplyStock: snapshot.supplyStock
            )
        }
        let deletions = (state?.pendingDeletions ?? []).subtracting(mirror.deletionsInFlight)
        // Reconcile pending supply deletions against currently shared task
        // references so a supply re-referenced by any shared task is never deleted.
        let sharedSupplies = DataStore.sharedSupplyNames(in: snapshot.tasks)
        let pendingSupplyDeletions = (state?.pendingSupplyDeletions ?? [])
            .subtracting(sharedSupplies)
        if let stored = state?.pendingSupplyDeletions, stored != pendingSupplyDeletions {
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
        let snapshotSatisfied = hasBaseline
            && baseline != nil
            && changes == nil
            && (unconfirmed[householdID]?.isEmpty ?? true)
        guard changes != nil || !deletions.isEmpty || !supplyDeletions.isEmpty else {
            if snapshotSatisfied,
               state?.pendingFullPush == true,
               state?.pendingDeletions.isEmpty ?? true,
               pendingSupplyDeletions.isEmpty,
               mirror.deletionsInFlight.isEmpty,
               mirror.supplyDeletionsInFlight.isEmpty {
                let generation = baselineGenerations[householdID] ?? 0
                syncStates[householdID]?.pendingFullPush = false
                let previous = pushTail
                pushTail = Task { [weak self] in
                    await previous?.value
                    guard let self else { return }
                    #if DEBUG
                    if let hook = self.onBeforeIdleStateSave { await hook() }
                    #endif
                    guard self.isCurrentGeneration(generation, for: householdID),
                          let latest = self.syncStates[householdID] else { return }
                    await self.store.saveCloudSyncState(latest, for: householdID)
                }
            }
            if hadUnconfirmed,
               unconfirmed[householdID]?.isEmpty ?? true,
               syncStates[householdID]?.pendingDeletions.isEmpty ?? true,
               pendingSupplyDeletions.isEmpty,
               syncStates[householdID]?.pendingFullPush != true,
               syncStates[householdID]?.pendingEditTaskIDs.isEmpty ?? true,
               syncStates[householdID]?.pendingEditSupplyNames.isEmpty ?? true,
               mirror.deletionsInFlight.isEmpty,
               mirror.supplyDeletionsInFlight.isEmpty {
                onPushFinished?(householdID, false)
            }
            return
        }
        mirror.deletionsInFlight.formUnion(deletions)
        mirrors[householdID] = mirror
        enqueueRevisions[householdID, default: 0] &+= 1
        let enqueueRevision = enqueueRevisions[householdID] ?? 0

        let push = Push(
            target: snapshot.target,
            tasks: changes?.tasks ?? [],
            completions: changes?.completions ?? [],
            profile: changes?.profileChanged == true ? snapshot.profile : nil,
            supplyStock: changes?.supplyStock ?? [:],
            deletions: deletions,
            supplyDeletions: supplyDeletions,
            taskRevisions: changes?.taskRevisions ?? [:],
            profileRevision: changes?.profileRevision,
            supplyRevisions: changes?.supplyRevisions ?? [:],
            generation: baselineGenerations[householdID] ?? 0,
            enqueueRevision: enqueueRevision,
            clearsFullPushWhenIdle: snapshotSatisfied && state?.pendingFullPush == true
        )
        let previous = pushTail
        pushTail = Task { [weak self] in
            await previous?.value
            await self?.perform(push)
        }
    }

    /// Prune failure entries that are no longer present locally or already
    /// match the confirmed baseline (for example, after a pull converged).
    func reconcileUnconfirmed(
        for householdID: UUID,
        tasks: [HouseholdTask],
        completions: [TaskCompletion],
        profile: UserProfile,
        supplyStock: [String: SupplyStock]
    ) {
        let sharedTasks = tasks.filter { !$0.isPersonal }
        let shareableStock = DataStore.shareableSupplyStock(supplyStock, for: sharedTasks)
        reconcileUnconfirmed(
            for: householdID,
            snapshot: Snapshot(
                target: Household.newLocal(id: householdID, name: "", members: []),
                tasks: sharedTasks,
                completions: completions,
                profile: profile,
                supplyStock: shareableStock
            ),
            profileFingerprint: CloudMirror.fingerprint(of: profile),
            baseline: syncStates[householdID]?.baseline
        )
    }

    private func reconcileUnconfirmed(
        for householdID: UUID,
        snapshot: Snapshot,
        profileFingerprint: String?,
        baseline: CloudSyncBaseline?
    ) {
        guard var pending = unconfirmed[householdID] else { return }
        let tasksByID = Dictionary(snapshot.tasks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        pending.taskIDs = pending.taskIDs.filter { id in
            guard let task = tasksByID[id] else { return false }
            guard let baselineFP = baseline?.tasks[id.uuidString] else { return true }
            return CloudMirror.fingerprint(of: task) != baselineFP
        }
        let completionIDs = Set(snapshot.completions.map(\.id))
        pending.completionIDs = pending.completionIDs.filter { id in
            completionIDs.contains(id) && !(baseline?.completionIDs.contains(id) ?? false)
        }
        pending.supplyNames = pending.supplyNames.filter { supply in
            guard let current = snapshot.supplyStock[supply] else { return false }
            return baseline?.supplyStock[supply] != current
        }
        if let baselineProfile = baseline?.profileFingerprint, profileFingerprint == baselineProfile {
            pending.profileFailed = false
        }
        unconfirmed[householdID] = pending.isEmpty ? nil : pending
    }

    private func isCurrentGeneration(_ generation: UInt64, for householdID: UUID) -> Bool {
        (baselineGenerations[householdID] ?? 0) == generation
    }

    private func perform(_ push: Push) async {
        let householdID = push.target.id
        guard isCurrentGeneration(push.generation, for: householdID) else { return }
        var failed = false
        var landedTasks: [String: String] = [:]
        var landedCompletions: Set<UUID> = []
        var landedProfile: String?
        var landedSupplies: [String: SupplyStock] = [:]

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
            guard isCurrentGeneration(push.generation, for: householdID) else { return }
            mirrors[householdID]?.deletionsInFlight.subtract(push.deletions)
            clearInFlightSupplyDeletions(supplyBatch, in: householdID)
            if deleted {
                await finishSupplyDeletions(supplyBatch, recordDeletions: push.deletions, in: householdID)
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
            } else {
                failed = true
            }
        }
        var tasksSucceeded = true
        if !push.tasks.isEmpty {
            if await ckSync.pushTasks(push.tasks, household: push.target) {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                for task in push.tasks {
                    if let fingerprint = CloudMirror.fingerprint(of: task) {
                        landedTasks[task.id.uuidString] = fingerprint
                    }
                    unconfirmed[householdID]?.taskIDs.remove(task.id)
                }
            } else {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                let baseline = syncStates[householdID]?.baseline
                for task in push.tasks {
                    if let ownedRevision = push.taskRevisions[task.id],
                       mirrors[householdID]?.taskRevisions[task.id] == ownedRevision {
                        mirrors[householdID]?.tasks[task.id] = baseline?.tasks[task.id.uuidString]
                    }
                    unconfirmed[householdID, default: .init()].taskIDs.insert(task.id)
                }
                tasksSucceeded = false
                failed = true
            }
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
                    guard isCurrentGeneration(push.generation, for: householdID) else { return }
                    clearInFlightSupplyDeletions(deferredSupplyDeletions, in: householdID)
                    if deleted {
                        await finishSupplyDeletions(deferredSupplyDeletions, recordDeletions: [], in: householdID)
                        guard isCurrentGeneration(push.generation, for: householdID) else { return }
                    } else {
                        failed = true
                    }
                }
            } else {
                clearInFlightSupplyDeletions(activeSupplyDeletions, in: householdID)
            }
        }
        if !push.completions.isEmpty {
            let ids = push.completions.map(\.id)
            if await ckSync.pushCompletions(push.completions, household: push.target) {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                landedCompletions.formUnion(ids)
                unconfirmed[householdID]?.completionIDs.subtract(ids)
            } else {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                let baseline = syncStates[householdID]?.baseline
                for id in ids where !(baseline?.completionIDs.contains(id) ?? false) {
                    mirrors[householdID]?.completionIDs.remove(id)
                }
                unconfirmed[householdID, default: .init()].completionIDs.formUnion(ids)
                failed = true
            }
        }
        if let profile = push.profile {
            let sent = CloudMirror.fingerprint(of: profile)
            if await ckSync.pushProfile(profile, household: push.target) {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                landedProfile = sent
                unconfirmed[householdID]?.profileFailed = false
            } else {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                if let ownedRevision = push.profileRevision,
                   mirrors[householdID]?.profileRevision == ownedRevision {
                    mirrors[householdID]?.profileFingerprint = syncStates[householdID]?.baseline?.profileFingerprint
                }
                unconfirmed[householdID, default: .init()].profileFailed = true
                failed = true
            }
        }
        // Skip any supply that became pending-deletion while this push was queued
        // so an intervening save cannot republish now-private stock.
        let pendingSupplies = syncStates[householdID]?.pendingSupplyDeletions ?? []
        let supplyStockToPush = push.supplyStock.filter { !pendingSupplies.contains($0.key) }
        if !supplyStockToPush.isEmpty {
            if await ckSync.pushSupplyStock(supplyStockToPush, household: push.target) {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                landedSupplies = supplyStockToPush
                unconfirmed[householdID]?.supplyNames.subtract(supplyStockToPush.keys)
            } else {
                guard isCurrentGeneration(push.generation, for: householdID) else { return }
                let baseline = syncStates[householdID]?.baseline
                for supply in supplyStockToPush.keys {
                    if let ownedRevision = push.supplyRevisions[supply],
                       mirrors[householdID]?.supplyRevisions[supply] == ownedRevision {
                        mirrors[householdID]?.supplyStock[supply] = baseline?.supplyStock[supply]
                    }
                    unconfirmed[householdID, default: .init()].supplyNames.insert(supply)
                }
                failed = true
            }
        }
        if unconfirmed[householdID]?.isEmpty == true {
            unconfirmed[householdID] = nil
        }

        let pushedContent = !push.tasks.isEmpty || !push.completions.isEmpty || push.profile != nil || !supplyStockToPush.isEmpty
        let hasLandedContent = !landedTasks.isEmpty || !landedCompletions.isEmpty || landedProfile != nil || !landedSupplies.isEmpty
        let clearFullPushAfterIdleDelete = push.clearsFullPushWhenIdle
            && !failed
            && (enqueueRevisions[householdID] ?? 0) == push.enqueueRevision
        if hasLandedContent || (pushedContent && !failed) || clearFullPushAfterIdleDelete {
            await updateSyncState(for: householdID) { state in
                if hasLandedContent || (pushedContent && !failed) {
                    var baseline = state.baseline ?? CloudSyncBaseline()
                    let pendingDeletionStrings = Set(state.pendingDeletions.map(\.uuidString))
                    for (id, fingerprint) in landedTasks where !pendingDeletionStrings.contains(id) {
                        baseline.tasks[id] = fingerprint
                    }
                    let landedTaskIDs = Set(landedTasks.keys.compactMap(UUID.init(uuidString:)))
                    state.pendingEditTaskIDs.subtract(landedTaskIDs)
                    baseline.completionIDs.formUnion(landedCompletions.subtracting(state.pendingDeletions))
                    if let landedProfile {
                        baseline.profileFingerprint = landedProfile
                    }
                    for (supply, level) in landedSupplies where !state.pendingSupplyDeletions.contains(supply) {
                        baseline.supplyStock[supply] = level
                    }
                    state.pendingEditSupplyNames.subtract(landedSupplies.keys)
                    state.baseline = baseline
                }
                let noPendingWork = state.pendingDeletions.isEmpty
                    && state.pendingSupplyDeletions.isEmpty
                    && (unconfirmed[householdID]?.isEmpty ?? true)
                if state.baseline != nil, !failed, noPendingWork, (pushedContent || clearFullPushAfterIdleDelete) {
                    state.pendingFullPush = false
                }
            }
            guard isCurrentGeneration(push.generation, for: householdID) else { return }
        }
        let currentState = syncStates[householdID]
        let hasPendingDeletions = !(currentState?.pendingDeletions.isEmpty ?? true)
            || !(currentState?.pendingSupplyDeletions.isEmpty ?? true)
        onPushFinished?(householdID, failed || hasPendingDeletions || !(unconfirmed[householdID]?.isEmpty ?? true))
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
        await updateSyncState(for: householdID) {
            $0.pendingDeletions.subtract(recordDeletions)
            $0.seenRecordIDs.subtract(recordDeletions)
            $0.pendingSupplyDeletions.subtract(completedSupplyDeletions)
            for id in recordDeletions { $0.baseline?.tasks[id.uuidString] = nil }
            $0.baseline?.completionIDs.subtract(recordDeletions)
            for supply in completedSupplyDeletions { $0.baseline?.supplyStock[supply] = nil }
        }
    }

    /// Whether this household already has a persisted zone baseline.
    func hasBaseline(for householdID: UUID) async -> Bool {
        await syncState(for: householdID).baseline != nil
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
        let diffTasks = Set(sharedTasks.compactMap { task -> UUID? in
            guard let fingerprint = CloudMirror.fingerprint(of: task) else { return task.id }
            return baseline.tasks[task.id.uuidString] == fingerprint ? nil : task.id
        })
        let diffSupplies = Set(shareableStock.compactMap { supply, level in
            baseline.supplyStock[supply] == level ? nil : supply
        })
        return UnsentChanges(
            taskIDs: diffTasks.union(explicitTasks),
            supplyNames: diffSupplies.union(explicitSupplies)
        )
    }

    /// Whether anything still needs to reach the household's CloudKit zone.
    func hasUnsentSyncWork(for householdID: UUID, unsent: UnsentChanges) async -> Bool {
        if !unsent.taskIDs.isEmpty || !unsent.supplyNames.isEmpty { return true }
        let state = await syncState(for: householdID)
        if let pending = unconfirmed[householdID], !pending.isEmpty {
            return true
        }
        return state.pendingFullPush
            || !state.pendingDeletions.isEmpty
            || !state.pendingSupplyDeletions.isEmpty
    }

    /// A pull read the zone: drop what someone else deleted and record the
    /// fetched zone values (without overwriting local edits kept by
    /// `CloudMerge`, or clobbering newer in-flight mirror entries). Recording
    /// the fetched value ensures that reverting a failed local edit back to an
    /// older pre-pull value still uploads against the newer zone state.
    /// When `authoritativeStock` is true (a complete fetch), supply entries
    /// absent from both the zone snapshot and `sharedSupplies` are removed
    /// from the baseline and mirror so later re-sharing re-uploads them
    /// without recreating deleted stock records during the pull itself.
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
        let state = await syncState(for: householdID)
        let previousBaselineTasks = state.baseline?.tasks ?? [:]
        let previousBaselineStock = state.baseline?.supplyStock ?? [:]
        var baseline = state.baseline ?? CloudSyncBaseline()
        for id in remotelyDeleted {
            baseline.tasks[id.uuidString] = nil
        }
        baseline.completionIDs.subtract(remotelyDeleted)
        for task in tasks {
            baseline.tasks[task.id.uuidString] = CloudMirror.fingerprint(of: task)
        }
        baseline.completionIDs.formUnion(completionIDs)
        var removedSupplies: Set<String> = []
        if authoritativeStock {
            removedSupplies = Set(baseline.supplyStock.keys)
                .subtracting(supplyStock.keys)
                .subtracting(unsent.supplyNames)
                .subtracting(sharedSupplies)
            for supply in removedSupplies {
                baseline.supplyStock[supply] = nil
            }
        }
        for (supply, level) in supplyStock {
            baseline.supplyStock[supply] = level
        }

        var mirror = mirrors[householdID] ?? CloudMirror(baseline: baseline)
        mirror.forget(remotelyDeleted)
        let tasksForMirror = tasks.filter { task in
            !unsent.taskIDs.contains(task.id)
                || mirror.tasks[task.id] == previousBaselineTasks[task.id.uuidString]
        }
        mirror.seed(tasks: tasksForMirror, completionIDs: completionIDs)
        let removableFromMirror = removedSupplies.filter { supply in
            mirror.supplyStock[supply] == previousBaselineStock[supply]
        }
        if !removableFromMirror.isEmpty {
            mirror.forgetSupplies(removableFromMirror)
        }
        let stockForMirror = supplyStock.filter { supply, _ in
            !unsent.supplyNames.contains(supply)
                || mirror.supplyStock[supply] == previousBaselineStock[supply]
        }
        mirror.seedSupplies(stockForMirror)
        mirrors[householdID] = mirror

        unconfirmed[householdID]?.taskIDs.subtract(remotelyDeleted)
        unconfirmed[householdID]?.completionIDs.subtract(remotelyDeleted.union(completionIDs))
        if unconfirmed[householdID]?.isEmpty == true { unconfirmed[householdID] = nil }

        await updateSyncState(for: householdID) {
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
        baselineGenerations[householdID, default: 0] &+= 1
        var mirror = CloudMirror()
        mirror.seed(tasks: tasks, completionIDs: completionIDs)
        mirror.profileFingerprint = CloudMirror.fingerprint(of: profile)
        mirror.seedSupplies(supplyStock)
        mirrors[householdID] = mirror
        unconfirmed[householdID] = nil
        let baseline = mirror.asBaseline
        await updateSyncState(for: householdID) {
            $0.baseline = baseline
            $0.pendingFullPush = false
            $0.pendingEditTaskIDs.removeAll()
            $0.pendingEditSupplyNames.removeAll()
        }
    }

    /// Clears the in-memory mirror and stored baseline. Sets `pendingFullPush`
    /// so a full upload immediately afterwards (such as restoring a backup)
    /// is not held back by the missing-baseline guard. Callers that stop
    /// sharing reset the entire `CloudSyncState` afterwards.
    func forgetMirror(of householdID: UUID) async {
        baselineGenerations[householdID, default: 0] &+= 1
        mirrors[householdID] = nil
        unconfirmed[householdID] = nil
        var state = await syncState(for: householdID, seedMirror: false)
        let before = state
        state.baseline = nil
        state.pendingFullPush = true
        state.pendingEditTaskIDs.removeAll()
        state.pendingEditSupplyNames.removeAll()
        syncStates[householdID] = state
        if state != before { await store.saveCloudSyncState(state, for: householdID) }
    }

    /// Drops all cached mirrors, unconfirmed failures, and per-household sync states.
    func resetAll() {
        let knownIDs = Set(mirrors.keys)
            .union(syncStates.keys)
            .union(unconfirmed.keys)
            .union(baselineGenerations.keys)
        for id in knownIDs {
            baselineGenerations[id, default: 0] &+= 1
        }
        mirrors.removeAll()
        syncStates.removeAll()
        unconfirmed.removeAll()
        enqueueRevisions.removeAll()
    }

    /// The household was removed from this device: drop everything held for
    /// it. Unlike `forgetMirror`, saves nothing, because its directory is
    /// gone; a push still in flight or queued stops and records nothing.
    func forget(householdID: UUID) {
        baselineGenerations[householdID, default: 0] &+= 1
        mirrors[householdID] = nil
        syncStates[householdID] = nil
        unconfirmed[householdID] = nil
        enqueueRevisions[householdID] = nil
    }

    /// Lets queued pushes land before a pull or cloud cleanup reads the zone.
    func waitForPushes() async {
        await pushTail?.value
    }

    func syncState(for householdID: UUID) async -> CloudSyncState {
        await syncState(for: householdID, seedMirror: true)
    }

    private func syncState(for householdID: UUID, seedMirror: Bool) async -> CloudSyncState {
        if let state = syncStates[householdID] { return state }
        let loaded = await store.loadCloudSyncState(for: householdID)
        if let state = syncStates[householdID] { return state }
        syncStates[householdID] = loaded
        if seedMirror, mirrors[householdID] == nil, let baseline = loaded.baseline {
            mirrors[householdID] = CloudMirror(baseline: baseline)
        }
        return loaded
    }

    func updateSyncState(for householdID: UUID, _ change: (inout CloudSyncState) -> Void) async {
        var state = await syncState(for: householdID)
        let before = state
        change(&state)
        syncStates[householdID] = state
        if state != before { await store.saveCloudSyncState(state, for: householdID) }
    }

    /// Remember to delete these records from the household's zone; the next
    /// push sends them, and retries until they land. The mirror and baseline
    /// forget them, so a task made shared again later is sent in full.
    func queueDeletion(of ids: Set<UUID>, in householdID: UUID) async {
        _ = await syncState(for: householdID)
        mirrors[householdID]?.forget(ids)
        unconfirmed[householdID]?.taskIDs.subtract(ids)
        unconfirmed[householdID]?.completionIDs.subtract(ids)
        if unconfirmed[householdID]?.isEmpty == true { unconfirmed[householdID] = nil }
        await updateSyncState(for: householdID) {
            $0.pendingDeletions.formUnion(ids)
            $0.pendingEditTaskIDs.subtract(ids)
            for id in ids { $0.baseline?.tasks[id.uuidString] = nil }
            $0.baseline?.completionIDs.subtract(ids)
        }
    }

    /// A task made shared again before its deletion was sent: keep it.
    /// One already sent is deleted first, then saved again by a later push.
    func cancelDeletion(of id: UUID, in householdID: UUID) async {
        await updateSyncState(for: householdID) { _ = $0.pendingDeletions.remove(id) }
    }

    /// Remember to delete these supply stock records from the household's
    /// zone; the next push sends them, and retries until they land. The
    /// mirror and baseline forget them, so a supply referenced by a shared
    /// task again later is sent in full.
    func queueSupplyDeletion(of supplies: Set<String>, in householdID: UUID) async {
        guard !supplies.isEmpty else { return }
        _ = await syncState(for: householdID)
        var mirror = mirrors[householdID] ?? CloudMirror()
        mirror.forgetSupplies(supplies)
        for supply in supplies {
            nextSupplyDeletionRevision &+= 1
            mirror.supplyDeletionRevisions[supply] = nextSupplyDeletionRevision
        }
        mirrors[householdID] = mirror
        unconfirmed[householdID]?.supplyNames.subtract(supplies)
        if unconfirmed[householdID]?.isEmpty == true { unconfirmed[householdID] = nil }
        await updateSyncState(for: householdID) {
            $0.pendingSupplyDeletions.formUnion(supplies)
            $0.pendingEditSupplyNames.subtract(supplies)
            for supply in supplies { $0.baseline?.supplyStock[supply] = nil }
        }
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
