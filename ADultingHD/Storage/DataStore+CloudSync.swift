import Foundation
import CloudKit
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "DataStore")

/// Pushing to and pulling from a shared household's CloudKit zone, and
/// preparing a share.
extension DataStore {
    private func personalTaskIDsForSync(householdID: UUID) -> Set<UUID> {
        guard let household = householdIndex.households.first(where: { $0.id == householdID }) else {
            return Set(tasks.filter(\.isPersonal).map(\.id))
        }
        return household.personalTaskIDs
            .union(household.cloudPersonalTaskIDs)
            .subtracting(household.pendingPersonalTaskReleases)
            .union(tasks.filter(\.isPersonal).map(\.id))
    }

    /// Completions are global across household workspaces, so every personal
    /// ownership source must be excluded before uploading to any one zone.
    func privateTaskIDsForCompletionSync() -> Set<UUID> {
        var privateTaskIDs = Set<UUID>()
        for household in householdIndex.households {
            privateTaskIDs.formUnion(household.allPrivateTaskIDs)
        }
        privateTaskIDs.formUnion(householdIndex.orphanedPersonalTaskIDs)
        privateTaskIDs.formUnion(tasks.filter(\.isPersonal).map(\.id))
        return privateTaskIDs
    }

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

    /// Queue whatever in `householdID` differs from its CloudKit mirror.
    /// Call with the workspace lock held; the network work happens later.
    func enqueueCloudPush(for householdID: UUID) {
        guard let target = cloudKitSyncTarget(for: householdID) else { return }
        let personalIDs = personalTaskIDsForSync(householdID: householdID)
        cloudSync.enqueue(.init(
            target: target,
            // Personal tasks never go to the zone; changes to which tasks
            // are personal are tracked by `personalTaskIDs`.
            tasks: tasks.filter { !$0.isPersonal && !personalIDs.contains($0.id) },
            completions: completions,
            privateTaskIDs: privateTaskIDsForCompletionSync,
            profile: profile,
            personalTaskIDs: personalIDs,
            releasedTaskIDs: target.pendingPersonalTaskReleases,
            supplyStock: supplyStock,
            cleanupHouseholds: householdIndex.households
        ))
    }

    /// Personal tasks made shared again reached the zone: stop tracking them.
    func personalTaskReleasesSynced(_ taskIDs: Set<UUID>, in householdID: UUID) async {
        guard let position = householdIndex.households.firstIndex(where: { $0.id == householdID }) else { return }
        editHouseholdIndex { $0.households[position].pendingPersonalTaskReleases.subtract(taskIDs) }
        editHouseholdIndex { $0.households[position].cloudPersonalTaskIDs.subtract(taskIDs) }
        await store.saveHouseholdIndex(householdIndex)
    }

    func cloudPushFinished(failed: Bool) {
        if failed {
            cloudSyncProblem = .unsentChanges
        } else if cloudSyncProblem == .unsentChanges {
            cloudSyncProblem = nil
        }
    }

    /// Remember to delete this record from a shared household's zone; the
    /// next push sends it, and retries until it lands.
    func queueCloudDeletion(of id: UUID, in householdID: UUID) async {
        guard householdIndex.households.first(where: { $0.id == householdID })?.isCloudBacked == true else { return }
        await cloudSync.queueDeletion(of: id, in: householdID)
    }


    /// After an invite sheet closes without sending, or after sharing was
    /// stopped. A home whose share has nobody in it goes back to being
    /// private: no syncing, and it can be deleted offline. An unsent share
    /// stays in iCloud and the next invite reuses it.
    func reconcileShareAfterInvite() async {
        let target = activeHousehold
        guard target.ownerIsCurrentUser, target.shareRecordName != nil,
              let hasParticipants = try? await ckSync.ownedShareHasParticipants(for: target),
              !hasParticipants else { return }
        await mutateActiveWorkspace(expectedHouseholdID: target.id) {
            guard let position = householdIndex.households.firstIndex(where: { $0.id == target.id }) else { return }
            editHouseholdIndex { $0.households[position].shareRecordName = nil }
            cloudSync.forgetMirror(of: target.id)
            await store.saveHouseholdIndex(householdIndex)
        }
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
    ///   read-only CloudKit check rather than assumed either way.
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
    /// *possibly* shared (most owned households never are), so they get a
    /// best-effort check: attempted when CloudKit is reachable, silently
    /// skipped otherwise, so an ordinary offline local-only deletion is
    /// never blocked by a household that almost certainly has nothing to
    /// clean up.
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
            guard let hasShare = try? await ckSync.hasExistingShare(for: household), hasShare else { continue }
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
        var isolated = target
        isolated.zoneName = ZoneName.uniqueHousehold(for: target.id)
        if let index = householdIndex.households.firstIndex(where: { $0.id == target.id }) {
            editHouseholdIndex { $0.households[index] = isolated }
            await store.saveHouseholdIndex(householdIndex)
        }
        return isolated
    }

    private func recordShareWhileSerialized(_ share: CKShare, for householdID: UUID) async {
        guard let index = householdIndex.households.firstIndex(where: { $0.id == householdID }) else { return }
        editHouseholdIndex { $0.households[index].shareRecordName = share.recordID.recordName }
        await store.saveHouseholdIndex(householdIndex)
    }

    /// Pull latest from CloudKit and merge, preferring higher XP / more recent completions.
    /// Returns false only when a CloudKit pull was attempted and failed.
    @discardableResult
    func pullFromCloudKit() async -> Bool {
        // A pull that has to wait for the running one reports success; it
        // runs right after.
        await reloads.run(.cloudKit) {
            await householdWorkspaceStore.withSerializedAccess {
                await pullSerializedWorkspaceFromCloudKit(for: activeHousehold)
            }
        } ?? true
    }

    @discardableResult
    private func pullSerializedWorkspaceFromCloudKit(for target: Household) async -> Bool {
        guard activeHouseholdId == target.id,
              target.isCloudBacked,
              ckSync.isAvailable else { return true }
        await waitForCloudPushes()
        let payload: CloudKitPayload
        do {
            payload = try await ckSync.pullAllRequired(for: target)
        } catch {
            if !target.ownerIsCurrentUser, CloudKitSync.meansAccessLost(error) {
                lostAccessHouseholdIDs.insert(target.id)
            } else {
                cloudSyncProblem = .unreachable
            }
            return false
        }
        lostAccessHouseholdIDs.remove(target.id)
        cloudSyncProblem = nil
        await applyCloudKitPayloadWhileSerialized(payload, for: target)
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
            cloudSyncProblem = .iCloudUnavailable
            return false
        }
        return await pullFromCloudKit()
    }

    func applyCloudKitPayloadWhileSerialized(_ payload: CloudKitPayload, for target: Household) async {
        // Snapshot before merge for change detection
        let preProfiles = householdProfiles
        let preCompletionIDs = Set(completions.map(\.id))
        let preRank = leaderboard.firstIndex(where: { $0.id == profile.id }).map { $0 + 1 }

        let current = householdIndex.households.first(where: { $0.id == target.id }) ?? target
        let releasedPersonalTaskIDs = current.pendingPersonalTaskReleases
        let syncState = await cloudSync.syncState(for: target.id)
        let pendingDeletions = syncState.pendingDeletions
        let merge = CloudMerge.apply(payload, to: CloudMerge.Local(
            tasks: tasks,
            completions: completions,
            supplyStock: supplyStock,
            persistedPrivateTaskIDs: householdIndex.orphanedPersonalTaskIDs.union(current.allPrivateTaskIDs),
            releasedPersonalTaskIDs: releasedPersonalTaskIDs,
            pendingDeletions: pendingDeletions,
            seenRecordIDs: syncState.seenRecordIDs
        ), householdID: target.id)
        for task in merge.removedTasks {
            notificationManager?.cancelTaskReminder(for: task)
        }
        completions = merge.completions
        tasks = merge.tasks
        if let mergedStock = merge.supplyStock {
            supplyStock = mergedStock
            await store.saveSupplyStock(supplyStock, for: target.id)
        }

        // Refresh other members from their latest shared profile. The device
        // user's profile remains authoritative through iCloud Documents.
        if let hIdx = householdIndex.households.firstIndex(where: { $0.id == activeHouseholdId }) {
            editHouseholdIndex { $0.households[hIdx].cloudPersonalTaskIDs = merge.cloudPersonalTaskIDs.subtracting(releasedPersonalTaskIDs) }
            editHouseholdIndex { $0.households[hIdx].personalTaskIDs.formUnion(merge.localPersonalTaskIDs) }
            if let inviterName = payload.inviterName {
                editHouseholdIndex { $0.households[hIdx].inviterName = inviterName }
            }
            for cloudProfile in payload.profiles where cloudProfile.id != profile.id {
                editHouseholdIndex { $0.households[hIdx].upsertMember(cloudProfile) }
            }
            if let formerMemberIDs = payload.formerMemberIDs?.subtracting([profile.id]) {
                editHouseholdIndex { $0.households[hIdx].formerMemberIDs = formerMemberIDs }
            }
        }

        cloudSync.recordPull(
            into: target.id,
            remotelyDeleted: merge.remotelyDeleted,
            tasks: tasks.filter { merge.cloudTaskIDs.contains($0.id) },
            completionIDs: payload.completions.map(\.id),
            personalTaskIDs: merge.cloudPersonalTaskIDs,
            supplyStock: payload.supplyStock
        )
        if let fetched = payload.recordIDs {
            await cloudSync.updateSyncState(for: target.id) { $0.seenRecordIDs = fetched.subtracting(pendingDeletions) }
        }
        // Chores assigned to someone who left go back to anyone. Only the
        // owner does this, after the pull is recorded, so the save below
        // pushes it once instead of every device racing to.
        if target.ownerIsCurrentUser, let formerMemberIDs = payload.formerMemberIDs, !formerMemberIDs.isEmpty {
            for position in tasks.indices where tasks[position].defaultAssigneeId.map(formerMemberIDs.contains) == true {
                tasks[position].defaultAssigneeId = nil
            }
        }

        // A pull never rewrites the device user's profile (that would give a
        // stale copy a fresh timestamp and let it beat a newer one from
        // another device), and its push only sends this device's unsent
        // changes, never the pulled records.
        await saveCurrentWorkspaceWhileSerialized(savesProfile: false)
        logger.info("☁️ CloudKit pull merged: \(self.tasks.count) tasks, \(self.completions.count) completions")

        detectHouseholdChanges(preProfiles: preProfiles, preCompletionIDs: preCompletionIDs, preRank: preRank)
        detectNameClashInJoinedHouseholds()
    }

    func detectHouseholdChanges(preProfiles: [UserProfile], preCompletionIDs: Set<UUID>, preRank: Int?) {
        let newActivities = HouseholdActivityDetector.activities(
            before: .init(profiles: preProfiles, completionIDs: preCompletionIDs, rank: preRank),
            members: householdProfiles,
            leaderboard: leaderboard,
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
        return try await householdWorkspaceStore.withSerializedAccess {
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
        AppDelegate.registerForRemoteNotifications()
        await ckSync.setup()
        guard ckSync.isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: ckSync.syncError ?? "unknown")
        }
        let target = try await isolateLegacyOnboardingHouseholdWhileSerialized()
        let share = try await ckSync.createOrFetchShare(for: target)
        #if DEBUG
        // scripts/test-sharing.sh reads this line to hand the URL to a second simulator.
        logger.info("☁️ Household share URL: \(share.url?.absoluteString ?? "no url", privacy: .public)")
        #endif
        await recordShareWhileSerialized(share, for: target.id)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        await ckSync.setupSubscriptions(for: target)
        let sharedTarget = householdIndex.households.first(where: { $0.id == target.id }) ?? target
        // This is still inside HouseholdWorkspaceStore's serialized boundary.
        // The throwing upload prevents a newer task/profile save from reaching
        // CloudKit first and prevents presenting an incomplete share.
        let personalTaskIDs = personalTaskIDsForSync(householdID: sharedTarget.id)
        let privateTaskIDs = privateTaskIDsForCompletionSync()
        let releasedPersonalTaskIDs = householdIndex.households
            .first(where: { $0.id == sharedTarget.id })?
            .pendingPersonalTaskReleases ?? []
        let shareableCompletions = Self.completionsForSharing(completions, householdID: target.id, privateTaskIDs: privateTaskIDs)
        try await ckSync.uploadInitialShareSnapshot(
            tasks: tasks,
            profile: profile,
            completions: shareableCompletions,
            supplyStock: supplyStock,
            personalTaskIDs: personalTaskIDs,
            deletingPersonalTaskIDs: releasedPersonalTaskIDs,
            personalCompletionCleanupHouseholds: householdIndex.households,
            household: sharedTarget
        )
        cloudSync.recordShareSnapshot(
            of: sharedTarget.id,
            tasks: tasks.filter { !personalTaskIDs.contains($0.id) },
            completionIDs: shareableCompletions.map(\.id),
            profile: profile,
            personalTaskIDs: personalTaskIDs,
            supplyStock: supplyStock
        )
        if !releasedPersonalTaskIDs.isEmpty {
            await personalTaskReleasesSynced(releasedPersonalTaskIDs, in: sharedTarget.id)
        }
        return PreparedHouseholdShare(
            share: share,
            container: ckSync.cloudContainer,
            householdID: sharedTarget.id,
            householdName: sharedTarget.name
        )
    }
}
