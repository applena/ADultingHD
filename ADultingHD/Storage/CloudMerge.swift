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
        /// Records this device deleted that CloudKit hasn't confirmed yet.
        var pendingDeletions: Set<UUID>
        /// Records this device saw in the zone on earlier pulls.
        var seenRecordIDs: Set<UUID>
        /// Shared task ids with local edits that have not reached the zone yet.
        var unsentTaskIDs: Set<UUID> = []
        /// Shareable supply names with local levels that have not reached the zone yet.
        var unsentSupplyNames: Set<String> = []
    }

    struct Result {
        var tasks: [HouseholdTask]
        var completions: [TaskCompletion]
        /// The merged levels, or nil when the zone changed none of them.
        var supplyStock: [String: SupplyStock]?
        /// Shared tasks the zone holds, after filtering out private ones.
        var cloudTaskIDs: Set<UUID>
        /// Records someone else deleted.
        var remotelyDeleted: Set<UUID>
    }

    static func apply(
        _ payload: CloudKitPayload,
        to local: Local,
        householdID: UUID,
        currentProfileID: UUID
    ) -> Result {
        // Personal tasks and completions live only on the user's devices;
        // the zone never holds them. A task made personal elsewhere left the
        // zone, so it leaves here like any deleted task (this user's other
        // devices get it back, as personal, through iCloud Documents). A
        // local personal task keeps winning over a shared copy of the same
        // id: its record deletion may not have landed yet.
        let localPersonalTaskIDs = Set(local.tasks.filter(\.isPersonal).map(\.id))
        let sharedCloudTasks = payload.tasks.filter {
            !local.pendingDeletions.contains($0.id)
                && !$0.isPersonal
                && !localPersonalTaskIDs.contains($0.id)
        }
        // Merge tasks: union by ID, keeping local custom and personal tasks
        // that are not part of the shared CloudKit snapshot.
        let cloudTaskIDs = Set(sharedCloudTasks.map(\.id))
        let localOnly = local.tasks.filter { !cloudTaskIDs.contains($0.id) }
        // Records someone else deleted (a task removed, a completion undone)
        // leave this device too, so they can't come back or be undone twice.
        // Tasks with unsent local edits stay intact so an offline edit isn't
        // silently discarded before it can retry or be reconciled.
        let remotelyDeleted = remotelyDeletedIDs(
            seen: local.seenRecordIDs,
            fetched: payload.recordIDs,
            personal: localPersonalTaskIDs
                .union(local.completions.filter(\.isPersonal).map(\.id))
                .union(local.unsentTaskIDs)
        )
        // Evict remotely deleted records and any previously imported spoofed
        // completions (created by another CloudKit user, which is immutable
        // server metadata). Only check creator — not lastModifier — on cached
        // entries so another participant cannot erase genuine local completions
        // by touching their remote copy. Compute keptCompletions first so a
        // remote record corrected to credit its true author can replace an
        // evicted cached spoof in the same pull.
        let keptCompletions = local.completions.filter { completion in
            let matchesHousehold = completion.matchesHouseholdOrLegacy(householdID)
            let deletedRemotely = remotelyDeleted.contains(completion.id) && matchesHousehold
            let previouslyImportedSpoof = !completion.isPersonal
                && matchesHousehold
                && payload.hasSpoofedAuthorship(for: completion, currentProfileID: currentProfileID, creatorOnly: true)
            return !deletedRemotely && !previouslyImportedSpoof
        }
        // Merge completions: union by ID. Drop any incoming completion authored
        // or modified by a CloudKit user that contradicts the claimed profile
        // (for the current user, legacy nil profileId, or any household member
        // with a known MemberProfile creator), since shared zones grant
        // read/write to every participant.
        let keptCompletionIDs = Set(keptCompletions.map(\.id))
        let newCompletions = payload.completions.filter { completion in
            cloudTaskIDs.contains(completion.taskId)
                && !keptCompletionIDs.contains(completion.id)
                && !local.pendingDeletions.contains(completion.id)
                && !payload.hasSpoofedAuthorship(for: completion, currentProfileID: currentProfileID)
        }.map { completion in
            var scoped = completion
            scoped.householdId = householdID
            return scoped
        }
        let completions = (keptCompletions + newCompletions).sorted { $0.completedAt > $1.completedAt }
        let tasks = mergeCloudTasks(
            sharedCloudTasks, preserving: local.tasks,
            completions: completions.lazy.filter { $0.matchesHouseholdOrLegacy(householdID) },
            unsentTaskIDs: local.unsentTaskIDs
        ) + localOnly.filter { !remotelyDeleted.contains($0.id) }

        // Queued pushes normally land before this pull, so the zone's levels
        // are newer — except for supplies still unsent locally (for example,
        // after a failed push), which keep their local level until they land.
        // Only apply levels for supplies still referenced by a shared task so
        // stale/legacy cloud records never overwrite a personal-only supply.
        let sharedSupplies = Set(tasks.lazy.filter { !$0.isPersonal }.flatMap(\.supplies))
        let sharedCloudStock = payload.supplyStock.filter {
            sharedSupplies.contains($0.key) && !local.unsentSupplyNames.contains($0.key)
        }
        let stockChanged = sharedCloudStock.contains { local.supplyStock[$0.key] != $0.value }
        let supplyStock = stockChanged
            ? local.supplyStock.merging(sharedCloudStock) { _, remote in remote }
            : nil

        return Result(
            tasks: tasks,
            completions: completions,
            supplyStock: supplyStock,
            cloudTaskIDs: cloudTaskIDs,
            remotelyDeleted: remotelyDeleted
        )
    }

    /// Ids this device saw in the zone before that a complete fetch no
    /// longer has: someone deleted them. A partial or missing fetch proves
    /// nothing, and `personal` tasks and completions are never in the zone
    /// to begin with.
    static func remotelyDeletedIDs(
        seen: Set<UUID>, fetched: Set<UUID>?, personal: Set<UUID>
    ) -> Set<UUID> {
        guard let fetched else { return [] }
        return seen.subtracting(fetched).subtracting(personal)
    }

    /// CloudKit's production schema predates the local-only recurrence fields.
    /// Keep those values for tasks already known on this device while taking
    /// the cloud record as the source of truth for the shared task fields.
    /// A newly joined device has no local anchor and therefore uses the
    /// server-managed record creation date from `HouseholdTask.init(from:)`.
    ///
    /// `lastCompleted` comes from the household's merged completion history
    /// when the task has any (so undo still moves it back), else from the cloud record. A
    /// local reschedule or one-time due date is dropped once that date is
    /// newer than what this device knew: a housemate already did the chore.
    static func mergeCloudTasks(
        _ cloudTasks: [HouseholdTask],
        preserving localTasks: [HouseholdTask],
        completions: some Sequence<TaskCompletion>,
        unsentTaskIDs: Set<UUID> = []
    ) -> [HouseholdTask] {
        let localByID = Dictionary(localTasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let latestCompletion = latestCompletionDates(completions)
        return cloudTasks.map { cloudTask in
            if unsentTaskIDs.contains(cloudTask.id), let localTask = localByID[cloudTask.id] {
                var merged = localTask
                let fallbackDate = [localTask.lastCompleted, cloudTask.lastCompleted].compactMap { $0 }.max()
                merged.lastCompleted = latestCompletion[cloudTask.id] ?? fallbackDate
                let completedElsewhere = (merged.lastCompleted ?? .distantPast) > (localTask.lastCompleted ?? .distantPast)
                if completedElsewhere {
                    merged.scheduledOverrideDate = nil
                }
                return merged
            }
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
    static func latestCompletionDates(_ completions: some Sequence<TaskCompletion>) -> [UUID: Date] {
        completions.reduce(into: [:]) { result, completion in
            result[completion.taskId] = max(result[completion.taskId] ?? .distantPast, completion.completedAt)
        }
    }
}
