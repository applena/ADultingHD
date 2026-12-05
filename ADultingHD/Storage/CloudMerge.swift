import Foundation

/// How a CloudKit pull folds into a household's local workspace. Pure: it
/// takes what this device holds and what the zone returned, and says what
/// the workspace becomes. `DataStore` applies the result and persists it.
enum CloudMerge {
    /// What this device holds for the household being pulled.
    struct Local {
        var tasks: [HouseholdTask]
        var completions: [TaskCompletion]
        var supplyStock: [String: SupplyStock]
        /// Tasks this device keeps private, from the household index.
        var persistedPrivateTaskIDs: Set<UUID>
        /// Personal tasks being made shared again.
        var releasedPersonalTaskIDs: Set<UUID>
        /// Records this device deleted that CloudKit hasn't confirmed yet.
        var pendingDeletions: Set<UUID>
        /// Records this device saw in the zone on earlier pulls.
        var seenRecordIDs: Set<UUID>
    }

    struct Result {
        var tasks: [HouseholdTask]
        var completions: [TaskCompletion]
        /// The merged levels, or nil when the zone changed none of them.
        var supplyStock: [String: SupplyStock]?
        var localPersonalTaskIDs: Set<UUID>
        var cloudPersonalTaskIDs: Set<UUID>
        /// Shared tasks the zone holds, after filtering out private ones.
        var cloudTaskIDs: Set<UUID>
        /// Records someone else deleted.
        var remotelyDeleted: Set<UUID>
        /// Local tasks that left because someone else deleted them.
        var removedTasks: [HouseholdTask]
    }

    static func apply(_ payload: CloudKitPayload, to local: Local, householdID: UUID) -> Result {
        // Personal tasks are intentionally local-only. Keep a local personal
        // copy, while a UUID-only CloudKit marker removes any stale shared
        // copy from this device without exposing the task's private details.
        let localPersonalTaskIDs = Set(local.tasks.filter(\.isPersonal).map(\.id))
        let cloudPersonalTaskIDs = payload.personalTaskIDs
            .union(payload.tasks.filter(\.isPersonal).map(\.id))
        let sharedCloudTasks = payload.tasks.filter {
            !local.pendingDeletions.contains($0.id)
                && !$0.isPersonal
                && !localPersonalTaskIDs.contains($0.id)
                && !cloudPersonalTaskIDs.contains($0.id)
                && !local.persistedPrivateTaskIDs.contains($0.id)
        }
        // Merge tasks: union by ID, keeping local custom and personal tasks
        // that are not part of the shared CloudKit snapshot.
        let cloudTaskIDs = Set(sharedCloudTasks.map(\.id))
        let localOnly = local.tasks.filter { task in
            !cloudTaskIDs.contains(task.id)
                && (!cloudPersonalTaskIDs.contains(task.id)
                    || task.isPersonal
                    || local.releasedPersonalTaskIDs.contains(task.id))
        }
        let personalTaskIDs = localPersonalTaskIDs
            .union(cloudPersonalTaskIDs)
            .union(local.persistedPrivateTaskIDs)
        // Records someone else deleted (a task removed, a completion undone)
        // leave this device too, so they can't come back or be undone twice.
        let remotelyDeleted = remotelyDeletedIDs(
            seen: local.seenRecordIDs,
            fetched: payload.recordIDs,
            privateTaskIDs: personalTaskIDs
        )
        // Merge completions: union by ID.
        let localCompletionIDs = Set(local.completions.map(\.id))
        let newCompletions = payload.completions.filter {
            cloudTaskIDs.contains($0.taskId) && !personalTaskIDs.contains($0.taskId)
                && !localCompletionIDs.contains($0.id)
                && !local.pendingDeletions.contains($0.id)
        }.map { completion in
            var scoped = completion
            scoped.householdId = householdID
            return scoped
        }
        let keptCompletions = local.completions.filter {
            !(remotelyDeleted.contains($0.id) && ($0.householdId == nil || $0.householdId == householdID))
        }
        let completions = (keptCompletions + newCompletions).sorted { $0.completedAt > $1.completedAt }
        let tasks = mergeCloudTasks(sharedCloudTasks, preserving: local.tasks, completions: completions)
            + localOnly.filter { !remotelyDeleted.contains($0.id) }

        // Queued pushes landed before this pull, so the zone's levels are
        // the newest anyone set.
        let stockChanged = payload.supplyStock.contains { local.supplyStock[$0.key] != $0.value }
        let supplyStock = stockChanged
            ? local.supplyStock.merging(payload.supplyStock) { _, remote in remote }
            : nil

        return Result(
            tasks: tasks,
            completions: completions,
            supplyStock: supplyStock,
            localPersonalTaskIDs: localPersonalTaskIDs,
            cloudPersonalTaskIDs: cloudPersonalTaskIDs,
            cloudTaskIDs: cloudTaskIDs,
            remotelyDeleted: remotelyDeleted,
            removedTasks: localOnly.filter { remotelyDeleted.contains($0.id) }
        )
    }

    /// Ids this device saw in the zone before that a complete fetch no
    /// longer has: someone deleted them. A partial or missing fetch proves
    /// nothing, and private tasks are never in the zone to begin with.
    static func remotelyDeletedIDs(
        seen: Set<UUID>, fetched: Set<UUID>?, privateTaskIDs: Set<UUID>
    ) -> Set<UUID> {
        guard let fetched else { return [] }
        return seen.subtracting(fetched).subtracting(privateTaskIDs)
    }

    /// CloudKit's production schema predates the local-only recurrence fields.
    /// Keep those values for tasks already known on this device while taking
    /// the cloud record as the source of truth for the shared task fields.
    /// A newly joined device has no local anchor and therefore uses the
    /// server-managed record creation date from `HouseholdTask.init(from:)`.
    ///
    /// `lastCompleted` comes from the merged completion history when the task
    /// has any (so undo still moves it back), else from the cloud record. A
    /// local reschedule or one-time due date is dropped once that date is
    /// newer than what this device knew: a housemate already did the chore.
    static func mergeCloudTasks(
        _ cloudTasks: [HouseholdTask],
        preserving localTasks: [HouseholdTask],
        completions: [TaskCompletion]
    ) -> [HouseholdTask] {
        let localByID = Dictionary(localTasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let latestCompletion = latestCompletionDates(completions)
        return cloudTasks.map { cloudTask in
            var merged = cloudTask
            merged.lastCompleted = latestCompletion[cloudTask.id] ?? cloudTask.lastCompleted
            guard let localTask = localByID[cloudTask.id] else { return merged }
            if cloudTask.lastCompleted == nil, localTask.lastCompleted == nil {
                merged.createdAt = localTask.createdAt
            }
            merged.templateID = localTask.templateID
            merged.createdBy = localTask.createdBy
            let completedElsewhere = (merged.lastCompleted ?? .distantPast) > (localTask.lastCompleted ?? .distantPast)
            if !completedElsewhere {
                merged.scheduledOverrideDate = localTask.scheduledOverrideDate
            }
            return merged
        }
    }

    /// Each task's most recent completion: the source of `lastCompleted`.
    static func latestCompletionDates(_ completions: [TaskCompletion]) -> [UUID: Date] {
        completions.reduce(into: [:]) { result, completion in
            result[completion.taskId] = max(result[completion.taskId] ?? .distantPast, completion.completedAt)
        }
    }
}
