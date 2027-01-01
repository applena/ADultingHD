import Foundation
import CloudKit
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "DataStore")

/// Pushing to and pulling from a shared household's CloudKit zone, and
/// preparing a share.
extension DataStore {
    /// The household to push to, or nil when a save must stay local: sharing
    /// is off on this device, CloudKit is unavailable, or the household has
    /// no zone (never shared or joined). Sharing one household must not make
    /// every other household on the device issue CloudKit requests.
    nonisolated static func cloudKitSyncTarget(
        for householdID: UUID,
        in households: [Household],
        sharingEnabled: Bool,
        cloudKitAvailable: Bool
    ) -> Household? {
        guard sharingEnabled, cloudKitAvailable,
              let target = households.first(where: { $0.id == householdID }),
              target.isCloudBacked else { return nil }
        return target
    }

    private func cloudKitSyncTarget(for householdID: UUID) -> Household? {
        Self.cloudKitSyncTarget(
            for: householdID,
            in: householdIndex.households,
            sharingEnabled: isHouseholdSharingEnabled,
            cloudKitAvailable: ckSync.isAvailable
        )
    }

    // MARK: - CloudKit push queue

    /// Supplies referenced by at least one non-personal task.
    nonisolated static func sharedSupplyNames(in tasks: [HouseholdTask]) -> Set<String> {
        Set(tasks.lazy.filter { !$0.isPersonal }.flatMap(\.supplies))
    }

    /// Filters `supplyStock` to supplies referenced by at least one shared task.
    /// Supplies used exclusively by personal tasks (or unreferenced by any shared
    /// task) stay local / iCloud-Documents-only and never upload to CloudKit.
    nonisolated static func shareableSupplyStock(
        _ stock: [String: SupplyStock],
        for tasks: [HouseholdTask]
    ) -> [String: SupplyStock] {
        let shared = sharedSupplyNames(in: tasks)
        return stock.filter { shared.contains($0.key) }
    }

    /// Supplies referenced by personal tasks or present in `supplyStock` that
    /// no shared task references. Used when re-sharing to purge stale
    /// `SupplyStock` records from the zone.
    nonisolated static func personalOnlySupplyNames(
        in tasks: [HouseholdTask],
        supplyStock: [String: SupplyStock]
    ) -> Set<String> {
        let shared = sharedSupplyNames(in: tasks)
        return Set(tasks.lazy.filter(\.isPersonal).flatMap(\.supplies))
            .union(supplyStock.keys)
            .subtracting(shared)
    }

    /// Queue whatever in `householdID` differs from its CloudKit zone.
    /// Call with the workspace lock held; the network work happens later.
    func enqueueCloudPush(for householdID: UUID) {
        guard let target = cloudKitSyncTarget(for: householdID) else { return }
        enqueueCloudPush(to: target, tasks: tasks, supplyStock: supplyStock)
    }

    private func enqueueCloudPush(to target: Household, tasks: [HouseholdTask], supplyStock: [String: SupplyStock]) {
        // A stand-in profile would reach housemates as another member. The
        // next push after the user's own loads sends what is still unsent.
        guard !missingCloudData.profile else { return }
        let sharedTasks = tasks.filter { !$0.isPersonal }
        cloudSync.enqueue(.init(
            target: target,
            // Personal tasks, their completions, and personal-only supplies never go to the zone.
            tasks: sharedTasks,
            completions: completions,
            profile: profile,
            supplyStock: Self.shareableSupplyStock(supplyStock, for: sharedTasks)
        ))
    }

    func cloudPushFinished(for householdID: UUID, failed: Bool) {
        if failed {
            cloudSyncProblems[householdID] = .unsentChanges
        } else if cloudSyncProblems[householdID] == .unsentChanges {
            cloudSyncProblems[householdID] = nil
        }
    }

    /// Queue what the other shared homes on this device still owe their
    /// zones, from their saved files. Nothing else retries them until they
    /// are active again. The push sends nothing for a home that matches
    /// its baseline.
    func retryInactiveHouseholdPushes() async {
        for id in householdIndex.households.map(\.id) {
            // Serialized per home, so it can't be switched to or removed while
            // its files are read, and a tap waits for one home at most.
            await householdWorkspaceStore.withSerializedAccess {
                guard id != activeHouseholdId, !lostAccessHouseholdIDs.contains(id),
                      let target = cloudKitSyncTarget(for: id) else { return }
                let savedTasks = await store.loadTasks(for: id, mirror: target.taskMirror)
                let savedStock = await store.loadSupplyStock(
                    for: id,
                    mirror: target.taskMirror,
                    sharedSupplies: Self.sharedSupplyNames(in: savedTasks)
                )
                // Loads what the last session left unsent.
                _ = await cloudSync.syncState(for: id)
                enqueueCloudPush(to: target, tasks: savedTasks, supplyStock: savedStock)
            }
        }
    }

    /// Remember to delete these records from a shared household's zone; the
    /// next push sends them, and retries until they land.
    func queueCloudDeletion(of ids: Set<UUID>, in householdID: UUID) async {
        guard !ids.isEmpty,
              householdIndex.households.first(where: { $0.id == householdID })?.isCloudBacked == true else { return }
        await cloudSync.queueDeletion(of: ids, in: householdID)
    }

    /// Remember to delete these supply stock records from a shared household's
    /// zone; the next push sends them, and retries until they land.
    func queueCloudSupplyDeletion(of supplies: Set<String>, in householdID: UUID) async {
        guard !supplies.isEmpty,
              householdIndex.households.first(where: { $0.id == householdID })?.isCloudBacked == true else { return }
        await cloudSync.queueSupplyDeletion(of: supplies, in: householdID)
    }


    /// After an invite sheet closes without sending, or after sharing was
    /// stopped. A home whose share has nobody in it goes back to being
    /// private: its zone is deleted with everything uploaded to it, so it
    /// stops syncing, can be deleted offline, and a later invite starts
    /// from what this device holds then. If CloudKit can't be read or the
    /// deletion fails, the home stays marked as shared so a later cleanup
    /// still finds the zone.
    func reconcileShareAfterInvite() async {
        // Serialized throughout, so no save queues a push into the zone and
        // no new invite starts between the check and the deletion.
        await mutateActiveWorkspace(expectedHouseholdID: activeHouseholdId) {
            let target = activeHousehold
            guard target.ownerIsCurrentUser, target.shareRecordName != nil else { return }
            let hadSharedRecords: Bool
            do {
                // Former members' last changes exist only in the zone.
                if try await ckSync.hasCloudZone(for: target) {
                    guard await pullSerializedWorkspaceFromCloudKit(for: target) else { return }
                }
                hadSharedRecords = await cloudSync.hasReceivedZone(of: target.id)
                guard try await discardUnsharedZone(of: target) == nil else { return }
            } catch {
                logger.warning("☁️ Kept the unshared household's zone: \(error.localizedDescription, privacy: .private)")
                return
            }
            await loadCloudChangesWhileSerialized()
            guard let position = householdIndex.households.firstIndex(where: { $0.id == target.id }) else { return }
            editHouseholdIndex { $0.households[position].shareRecordName = nil }
            cloudSyncProblems[target.id] = nil
            await saveSharingChangeWhileSerialized(of: target.id, hadSharedRecords: hadSharedRecords)
        }
    }

    /// Deletes an owned household's zone, with everything uploaded to it,
    /// unless its share has, or may have, someone in it: then the zone stays
    /// and that share is returned. Also forgets what this device knew about a
    /// deleted zone, so nothing missing from a later one counts as deleted.
    /// Local tasks, completions and supplies are untouched.
    ///
    /// Run before an unshared home is shared too: a zone left by an older
    /// build may hold records deleted here since, and the invite must not
    /// bring them back.
    @discardableResult
    func discardUnsharedZone(of target: Household) async throws -> CKShare? {
        await waitForCloudPushes()
        // Checked right before deleting: another of the owner's devices can
        // send an invite at any time. Participants are invited by name, so
        // the app never makes a public link; one made elsewhere may already
        // have been sent.
        if let share = try await ckSync.ownedShare(for: target),
           share.publicPermission != .none || share.participants.contains(where: { $0.role != .owner }) {
            return share
        }
        try await ckSync.removeHouseholdCloudData(for: target)
        await forgetZone(of: target.id)
        return nil
    }

    /// The household's zone is gone: forget what this device knew about it.
    private func forgetZone(of householdID: UUID) async {
        await cloudSync.forgetMirror(of: householdID)
        await cloudSync.updateSyncState(for: householdID) { $0 = CloudSyncState() }
    }

    /// Lets queued pushes land before a pull or cloud cleanup reads the zone.
    func waitForCloudPushes() async {
        await cloudSync.waitForPushes()
    }

    // MARK: - CloudKit Migration & Sync

    /// Households needing CloudKit cleanup before local deletion, split into
    /// two groups because `shareRecordName` alone isn't a reliable signal:
    /// builds before this feature never persisted it, so an owned household
    /// actually shared under an older build can still read `nil` here.
    /// - `confirmed`: known to need cleanup without a network round-trip —
    ///   `shareRecordName` is set, or the household is joined (a joined
    ///   household only exists because it was shared; the participant-leave
    ///   path re-derives the share directly from the zone, not this field).
    /// - `ambiguous`: every other owned household. Deliberately NOT narrowed
    ///   by the `isHouseholdSharingEnabled` device flag — that flag lives in
    ///   local `UserDefaults`, not the iCloud-synced `HouseholdIndex`, so a
    ///   second device on the same account (or a reinstall) starts with it
    ///   unset even for a household genuinely shared from another device,
    ///   which would silently skip the check entirely. Resolved by
    ///   `removeCloudKitDataBeforeLocalDeletion` with a best-effort,
    ///   read-only check for its zone rather than assumed either way.
    /// Internal (not `private`) so `DataStoreTests` can pin this decision
    /// logic directly — it's already been wrong twice (over-broad on the
    /// device flag, then blind to unbackfilled legacy shares) and doesn't
    /// touch CloudKit itself, so it's worth testing without needing a live
    /// `ckSync.setup()` call, which traps on an unsigned test build.
    func householdCloudKitCleanupTargets(from households: [Household]) -> (confirmed: [Household], ambiguous: [Household]) {
        var confirmed: [Household] = []
        var ambiguous: [Household] = []
        for household in households {
            if household.isCloudBacked {
                confirmed.append(household)
            } else {
                ambiguous.append(household)
            }
        }
        return (confirmed, ambiguous)
    }

    /// CloudKit cleanup is deliberately completed before local files are
    /// removed. `confirmed` households are known to be shared, so a failure
    /// to reach CloudKit for them blocks the deletion outright — retaining
    /// the local row is safer than stranding access on a server-side
    /// household with no local handle. `ambiguous` households are only
    /// *possibly* in CloudKit (most owned households never are), so they get
    /// a best-effort check for a zone, shared or not: attempted when CloudKit
    /// is reachable, silently skipped otherwise, so an ordinary offline
    /// local-only deletion is never blocked by a household that almost
    /// certainly has nothing to clean up.
    func removeCloudKitDataBeforeLocalDeletion(from households: [Household]) async throws {
        let (confirmed, ambiguous) = householdCloudKitCleanupTargets(from: households)
        guard !confirmed.isEmpty || !ambiguous.isEmpty else { return }
        await waitForCloudPushes()

        await ckSync.setup()
        guard ckSync.isAvailable else {
            guard confirmed.isEmpty else {
                throw CloudKitSyncError.iCloudUnavailable(status: ckSync.syncError ?? "unknown")
            }
            return
        }

        for household in confirmed {
            try await ckSync.removeHouseholdCloudData(for: household)
        }
        for household in ambiguous {
            guard let hasZone = try? await ckSync.hasCloudZone(for: household), hasZone else { continue }
            try await ckSync.removeHouseholdCloudData(for: household)
        }
    }

    /// Users who already reset data on a build that reused `HouseholdZone`
    /// arrive here with a local onboarding household that still points at the
    /// old share. Delete that legacy zone before creating the replacement so
    /// existing invitees lose access and the new invite gets a new URL.
    private func isolateLegacyOnboardingHouseholdWhileSerialized() async throws -> Household {
        let target = activeHousehold
        guard target.ownerIsCurrentUser,
              target.zoneName == ZoneName.household,
              target.shareRecordName == nil,
              !defaults.bool(forKey: PrefKey.hasCompletedOnboarding),
              !defaults.bool(forKey: PrefKey.householdSharingEnabled) else {
            return target
        }

        try await ckSync.removeHouseholdCloudData(for: target)
        await loadCloudChangesWhileSerialized()
        var isolated = target
        isolated.zoneName = ZoneName.uniqueHousehold(for: target.id)
        if let index = householdIndex.households.firstIndex(where: { $0.id == target.id }) {
            editHouseholdIndex { $0.households[index].zoneName = isolated.zoneName }
            await store.saveHouseholdIndex(householdIndex)
        }
        return isolated
    }

    private func recordShareWhileSerialized(_ share: CKShare, for target: Household) async {
        await loadCloudChangesWhileSerialized()
        // The share belongs to `target`'s zone, which another device may have
        // replaced since.
        guard let index = householdIndex.households.firstIndex(where: {
            $0.id == target.id && $0.zoneName == target.zoneName
        }) else { return }
        editHouseholdIndex { $0.households[index].shareRecordName = share.recordID.recordName }
        await saveSharingChangeWhileSerialized(of: target.id)
    }

    /// Fetches that may turn out outdated before a pull holds the workspace
    /// lock for one more, so it always ends.
    private static let maxUnlockedFetches = 3

    /// Pull latest from CloudKit and merge, preferring higher XP / more recent completions.
    /// The download doesn't hold the workspace lock, so taps don't wait for
    /// it. A change uploaded meanwhile may be missing from what was fetched;
    /// the pull then fetches again, which transfers only what changed since.
    /// Only when that keeps happening does a last, small fetch hold the lock.
    /// Returns false only when a CloudKit pull was attempted and failed.
    @discardableResult
    func pullFromCloudKit() async -> Bool {
        // A pull that has to wait for the running one reports success; it
        // runs right after.
        await reloads.run(.cloudKit) {
            for _ in 0..<Self.maxUnlockedFetches {
                if let succeeded = await pullFetchingWithoutLock() { return succeeded }
            }
            return await householdWorkspaceStore.withSerializedAccess {
                await pullSerializedWorkspaceFromCloudKit(for: activeHousehold)
            }
        } ?? true
    }

    /// One pull of the active home that takes the workspace lock only before
    /// and after its network work. Returns nil, changing nothing, when what it
    /// fetched may be older than what this device knows of the zone by now.
    private func pullFetchingWithoutLock() async -> Bool? {
        let started = await householdWorkspaceStore.withSerializedAccess { () -> (target: Household, hadBaseline: Bool)? in
            let target = activeHousehold
            return await queuePushBeforePull(of: target).map { (target, $0) }
        }
        guard let (target, hadBaseline) = started else { return true }
        await waitForCloudPushes()
        let revision = cloudSync.revision(of: target.id)
        let fetched = await fetchZone(of: target)
        return await householdWorkspaceStore.withSerializedAccess {
            // The user may have switched homes, or stopped syncing this one or
            // moved it to another zone. What was fetched, or why it couldn't
            // be, then says nothing about the home that is open.
            let current = activeHousehold
            guard current.id == target.id, current.isCloudBacked, current.zoneName == target.zoneName else { return true }
            // Only saves made under the lock queue pushes, so without one now
            // none can land during the merge. A failed fetch merges nothing.
            if case .success = fetched,
               cloudSync.revision(of: target.id) != revision || cloudSync.hasPushInProgress(for: target.id) {
                return nil
            }
            return await finishPullWhileSerialized(fetched, for: current, hadBaseline: hadBaseline)
        }
    }

    /// A pull that holds the workspace lock throughout.
    @discardableResult
    private func pullSerializedWorkspaceFromCloudKit(for target: Household) async -> Bool {
        guard let hadBaseline = await queuePushBeforePull(of: target) else { return true }
        await waitForCloudPushes()
        return await finishPullWhileSerialized(await fetchZone(of: target), for: target, hadBaseline: hadBaseline)
    }

    /// Queues what this device still owes the zone, so it lands before the
    /// zone is read. Returns whether the home had a baseline, or nil when
    /// there is nothing to pull.
    private func queuePushBeforePull(of target: Household) async -> Bool? {
        guard activeHouseholdId == target.id,
              target.isCloudBacked,
              ckSync.isAvailable else { return nil }
        let hadBaseline = await cloudSync.hasBaseline(for: target.id)
        enqueueCloudPush(for: target.id)
        return hadBaseline
    }

    private func fetchZone(of target: Household) async -> Result<CloudKitPayload, any Error> {
        do {
            return .success(try await ckSync.pullAllRequired(for: target))
        } catch {
            return .failure(error)
        }
    }

    /// Merges what a pull fetched, or records why it couldn't.
    private func finishPullWhileSerialized(
        _ fetched: Result<CloudKitPayload, any Error>, for target: Household, hadBaseline: Bool
    ) async -> Bool {
        let payload: CloudKitPayload
        switch fetched {
        case .success(let fetchedPayload):
            payload = fetchedPayload
        case .failure(let error):
            if !target.ownerIsCurrentUser, CloudKitSync.meansAccessLost(error) {
                lostAccessHouseholdIDs.insert(target.id)
            } else {
                cloudSyncProblems[target.id] = .unreachable
            }
            return false
        }
        lostAccessHouseholdIDs.remove(target.id)
        let skipRedundantPush = hadBaseline && cloudSyncProblems[target.id] == .unsentChanges
        let applied = await applyCloudKitPayloadWhileSerialized(
            payload,
            for: target,
            enqueuesCloudPush: !skipRedundantPush
        )
        guard applied else { return false }
        let remainingUnsent = await cloudSync.unsentChanges(
            for: target.id, tasks: tasks, supplyStock: supplyStock
        )
        cloudSyncProblems[target.id] = await cloudSync.hasUnsentSyncWork(
            for: target.id, unsent: remainingUnsent, completions: completions, profile: profile
        ) ? .unsentChanges : nil
        return true
    }

    /// Settings "Sync Now": re-read local and iCloud files, then pull the
    /// active household from CloudKit when it is shared. Returns false when
    /// the CloudKit pull failed.
    func syncNow() async -> Bool {
        // A reload already in flight would make load() return at once and
        // report a sync that hasn't happened yet; wait it out first.
        await reloads.waitUntilIdle()
        await load()
        guard isHouseholdSharingEnabled, activeHousehold.isCloudBacked else { return true }
        await ckSync.setup()
        guard ckSync.isAvailable else {
            cloudSyncProblems[activeHouseholdId] = .iCloudUnavailable
            return false
        }
        return await pullFromCloudKit()
    }

    /// What this device holds for a household, as `CloudMerge` input. Every
    /// merge with the zone builds it here, so none can miss an unsent edit or
    /// a deletion the zone hasn't confirmed.
    func cloudMergeInput(
        for householdID: UUID, tasks: [HouseholdTask], supplyStock: [String: SupplyStock]
    ) async -> CloudMerge.Local {
        let state = await cloudSync.syncState(for: householdID)
        let unsent = await cloudSync.unsentChanges(for: householdID, tasks: tasks, supplyStock: supplyStock)
        return CloudMerge.Local(
            tasks: tasks,
            completions: completions,
            supplyStock: supplyStock,
            pendingDeletions: state.pendingDeletions,
            seenRecordIDs: state.seenRecordIDs,
            unsentTaskIDs: unsent.taskIDs,
            unsentSupplyNames: unsent.supplyNames
        )
    }

    @discardableResult
    func applyCloudKitPayloadWhileSerialized(
        _ payload: CloudKitPayload,
        for target: Household,
        enqueuesCloudPush: Bool = true
    ) async -> Bool {
        // The zone took a while to fetch. Without this, the save below could
        // replace the index or personal records another device just wrote.
        var target = target
        if await loadCloudChangesWhileSerialized() {
            guard activeHousehold.id == target.id, activeHousehold.isCloudBacked,
                  activeHousehold.zoneName == target.zoneName else { return false }
            target = activeHousehold
        }
        // Snapshot before merge for change detection
        let activityBefore = activitySnapshot

        let local = await cloudMergeInput(for: target.id, tasks: tasks, supplyStock: supplyStock)
        let pendingDeletions = local.pendingDeletions
        let merge = CloudMerge.apply(payload, to: local, householdID: target.id, currentProfileID: profile.id)
        let preTasks = tasks
        let preCompletions = completions
        let preSupplyStock = supplyStock
        let preHouseholdIndex = householdIndex
        let previousSharedSupplies = Self.sharedSupplyNames(in: tasks)
        completions = merge.completions
        tasks = merge.tasks
        var stockSaved = true
        let sharedSuppliesAfterMerge = Self.sharedSupplyNames(in: tasks)
        let sharedSuppliesChanged = sharedSuppliesAfterMerge != previousSharedSupplies
        if let mergedStock = merge.supplyStock { supplyStock = mergedStock }
        var needsStockSave = merge.supplyStock != nil
        if !needsStockSave, target.taskMirror == .privateOnly {
            needsStockSave = sharedSuppliesChanged
                ? true
                : !(await store.hasPrivateSupplyStockMirror(for: target.id))
        }
        if needsStockSave {
            // Never forced: a pull changes no personal supply, so a newer
            // private iCloud copy from another device stays.
            stockSaved = await store.saveSupplyStock(
                supplyStock,
                for: target.id,
                mirror: target.taskMirror,
                sharedSupplies: sharedSuppliesAfterMerge
            )
        }

        // Refresh other members from their latest shared profile. The device
        // user's profile remains authoritative through iCloud Documents.
        if let hIdx = householdIndex.households.firstIndex(where: { $0.id == activeHouseholdId }) {
            if let inviterName = payload.inviterName {
                editHouseholdIndex { $0.households[hIdx].inviterName = inviterName }
            }
            for cloudProfile in payload.profiles where cloudProfile.id != profile.id && !pendingDeletions.contains(cloudProfile.id) {
                _ = editHouseholdIndex { $0.households[hIdx].upsertMember(cloudProfile) }
            }
            if let formerMemberIDs = payload.formerMemberIDs?.subtracting([profile.id]) {
                editHouseholdIndex { $0.households[hIdx].formerMemberIDs = formerMemberIDs }
            }
        }

        var needsPush = enqueuesCloudPush
        if payload.recordIDs != nil {
            // Reconcile existing CloudKit stock records against shared task
            // references so personal-only or unreferenced supplies uploaded by
            // older builds are purged from the zone during ordinary sync.
            let staleCloudSupplies = Set(payload.supplyStock.keys)
                .subtracting(sharedSuppliesAfterMerge)
            if !staleCloudSupplies.isEmpty {
                await queueCloudSupplyDeletion(of: staleCloudSupplies, in: target.id)
                needsPush = true
            }
        }
        // Chores assigned to someone who left go back to anyone. Only the
        // owner does this, so the save below pushes it once instead of every
        // device racing to.
        if target.ownerIsCurrentUser, let formerMemberIDs = payload.formerMemberIDs, !formerMemberIDs.isEmpty {
            for position in tasks.indices where tasks[position].defaultAssigneeId.map(formerMemberIDs.contains) == true {
                tasks[position].defaultAssigneeId = nil
                needsPush = true
            }
        }

        // Persist the merged workspace before updating `seenRecordIDs` or the
        // confirmed baseline so a crash or failed disk write can never pair
        // newer sync metadata with stale local files. A pull never rewrites the
        // device user's profile.
        let workspaceSaved = await saveCurrentWorkspaceWhileSerialized(savesProfile: false, enqueuesCloudPush: false)
        guard workspaceSaved && stockSaved else {
            tasks = preTasks
            completions = preCompletions
            supplyStock = preSupplyStock
            editHouseholdIndex { $0 = preHouseholdIndex }
            return false
        }
        if let fetched = payload.recordIDs {
            await cloudSync.updateSyncState(for: target.id) { $0.seenRecordIDs = fetched.subtracting(pendingDeletions) }
        }

        let fetchedCompletionIDs = Set(payload.completions.map(\.id))
        let zoneLatestByTask = CloudMerge.latestCompletionDates(
            completions.lazy.filter {
                $0.matchesHouseholdOrLegacy(target.id) && fetchedCompletionIDs.contains($0.id)
            }
        )
        let fetchedTasksByID = Dictionary(
            payload.tasks.filter { merge.cloudTaskIDs.contains($0.id) }.map { fetched -> (UUID, HouseholdTask) in
                var baselineTask = fetched
                if let zoneLatest = zoneLatestByTask[fetched.id] {
                    baselineTask.lastCompleted = zoneLatest
                }
                return (fetched.id, baselineTask)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let sharedSupplies = Self.sharedSupplyNames(in: tasks)
        await cloudSync.recordPull(
            into: target.id,
            remotelyDeleted: merge.remotelyDeleted,
            tasks: Array(fetchedTasksByID.values),
            completionIDs: payload.completions.map(\.id),
            supplyStock: Self.shareableSupplyStock(payload.supplyStock, for: tasks),
            unsent: .init(taskIDs: local.unsentTaskIDs, supplyNames: local.unsentSupplyNames),
            authoritativeStock: payload.recordIDs != nil,
            sharedSupplies: sharedSupplies
        )
        if needsPush {
            enqueueCloudPush(for: target.id)
        }
        logger.info("☁️ CloudKit pull merged: \(self.tasks.count) tasks, \(self.completions.count) completions")

        detectHouseholdChanges(since: activityBefore)
        detectNameClashInJoinedHouseholds()
        notificationManager?.reconcileTaskReminders()
        return true
    }

    /// What change detection compares against after a reload or pull.
    var activitySnapshot: HouseholdActivityDetector.Snapshot {
        .init(
            profiles: householdProfiles,
            completionIDs: Set(completions.map(\.id)),
            contributions: householdContributions
        )
    }

    func detectHouseholdChanges(since before: HouseholdActivityDetector.Snapshot) {
        let newActivities = HouseholdActivityDetector.activities(
            before: before,
            members: householdProfiles,
            contributions: householdContributions,
            completions: completions,
            currentUser: profile,
            now: Date()
        )
        guard !newActivities.isEmpty else { return }

        householdActivityFeed = Array((newActivities + householdActivityFeed).prefix(50))
        newActivities.forEach { notificationManager?.notifyHouseholdActivity($0) }
        logger.info("🏠 \(newActivities.count) new household activities detected")
    }

    /// Prepare a CKShare + container for presentation in UICloudSharingController.
    /// The share is saved (creating root + share atomically on first call, or
    /// reusing the existing one) so the share sheet has everything it needs
    /// to drive participant invites. The initial data snapshot finishes first
    /// so a recipient can never join an empty or stale share.
    struct PreparedHouseholdShare {
        let share: CKShare
        let container: CKContainer
        let householdID: UUID
        let householdName: String
    }

    func prepareHouseholdShare() async throws -> PreparedHouseholdShare {
        let expectedHouseholdID = activeHouseholdId
        return try await withCurrentWorkspace {
            guard activeHouseholdId == expectedHouseholdID else {
                throw CloudKitSyncError.shareCreationFailed(detail: "active household changed; try again")
            }
            return try await prepareHouseholdShareWhileSerialized()
        }
    }

    private func prepareHouseholdShareWhileSerialized() async throws -> PreparedHouseholdShare {
        guard activeHousehold.ownerIsCurrentUser else {
            throw CloudKitSyncError.shareCreationFailed(detail: "cannot share a household joined from someone else")
        }
        // Sharing moves the home to other iCloud files and uploads what is
        // here, so chores still on their way would be left behind.
        guard !missingCloudData.any else {
            throw CloudKitSyncError.shareCreationFailed(
                detail: "this home is still downloading from iCloud; try again when it finishes"
            )
        }
        AppDelegate.registerForRemoteNotifications()
        await ckSync.setup()
        guard ckSync.isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: ckSync.syncError ?? "unknown")
        }
        let target = try await isolateLegacyOnboardingHouseholdWhileSerialized()
        try await reconcileZoneBeforeSharing(target)
        let share = try await ckSync.createOrFetchShare(for: target)
        #if DEBUG
        // scripts/test-sharing.sh reads this line to hand the URL to a second simulator.
        logger.info("☁️ Household share URL: \(share.url?.absoluteString ?? "no url", privacy: .public)")
        #endif
        await recordShareWhileSerialized(share, for: target)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        await ckSync.setupSubscriptions(for: target)
        // Recording the share may have loaded another device's changes. The
        // upload sends the open home's chores, so it must still be this one,
        // in the zone that was shared.
        guard activeHouseholdId == target.id, activeHousehold.zoneName == target.zoneName else {
            throw CloudKitSyncError.shareCreationFailed(detail: "active household changed; try again")
        }
        let sharedTarget = activeHousehold
        try await uploadInitialShareSnapshotWhileSerialized(for: sharedTarget)
        return PreparedHouseholdShare(
            share: share,
            container: ckSync.cloudContainer,
            householdID: sharedTarget.id,
            householdName: sharedTarget.name
        )
    }

    /// The snapshot an invite uploads replaces the records it covers. For a
    /// home that isn't shared, drop any leftover zone first. For one that is,
    /// pull first, so inviting someone else can't undo housemates' changes
    /// this device hasn't seen. The household index can lag behind iCloud,
    /// so a zone whose share has people in it counts as shared too. If a
    /// shared home's zone is gone, creating the share makes a new one that
    /// needs everything again.
    func reconcileZoneBeforeSharing(_ target: Household) async throws {
        var target = target
        if target.shareRecordName == nil {
            guard let share = try await discardUnsharedZone(of: target) else { return }
            // Record the share, so the pull below treats the home as shared.
            await recordShareWhileSerialized(share, for: target)
            target.shareRecordName = share.recordID.recordName
        } else if try await !ckSync.hasCloudZone(for: target) {
            await forgetZone(of: target.id)
            return
        }
        guard await pullSerializedWorkspaceFromCloudKit(for: target) else {
            throw CloudKitSyncError.shareCreationFailed(
                detail: "the household's latest changes could not be read; try again"
            )
        }
        await waitForCloudPushes()
    }

    func uploadInitialShareSnapshotWhileSerialized(for sharedTarget: Household) async throws {
        // This is still inside HouseholdWorkspaceStore's serialized boundary.
        // The throwing upload prevents a newer task/profile save from reaching
        // CloudKit first and prevents presenting an incomplete share.
        let sharedTasks = tasks.filter { !$0.isPersonal }
        let shareableCompletions = Self.completionsForSharing(
            completions, householdID: sharedTarget.id, authoredBy: profile.id
        )
        let shareableStock = Self.shareableSupplyStock(supplyStock, for: sharedTasks)
        // A household shared before may still hold records of tasks made
        // personal while it wasn't shared, or supplies only personal tasks use.
        let personalRecordIDs = Set(tasks.filter(\.isPersonal).map(\.id))
            .union(completions.filter { $0.isPersonal && $0.householdId == sharedTarget.id }.map(\.id))
        let personalOnlySupplies = Self.personalOnlySupplyNames(in: tasks, supplyStock: supplyStock)
        // Once a pull has recorded what the zone holds, send only what it
        // lacks, so a change made elsewhere meanwhile isn't replaced.
        var confirmedTaskIDs: Set<UUID> = []
        var completionsToSend = shareableCompletions
        var stockToSend = shareableStock
        if let baseline = await cloudSync.syncState(for: sharedTarget.id).baseline {
            let unsent = await cloudSync.unsentChanges(
                for: sharedTarget.id, tasks: sharedTasks, supplyStock: shareableStock
            )
            confirmedTaskIDs = Set(sharedTasks.map(\.id)).subtracting(unsent.taskIDs)
            completionsToSend.removeAll { baseline.completionIDs.contains($0.id) }
            stockToSend = shareableStock.filter { unsent.supplyNames.contains($0.key) }
        }
        try await ckSync.uploadInitialShareSnapshot(
            tasks: sharedTasks,
            profile: profile,
            completions: completionsToSend,
            supplyStock: stockToSend,
            deleting: personalRecordIDs,
            deletingSupplies: personalOnlySupplies,
            skipping: confirmedTaskIDs,
            household: sharedTarget
        )
        await cloudSync.recordShareSnapshot(
            of: sharedTarget.id,
            tasks: sharedTasks,
            completionIDs: shareableCompletions.map(\.id),
            profile: profile,
            supplyStock: shareableStock
        )
    }
}
