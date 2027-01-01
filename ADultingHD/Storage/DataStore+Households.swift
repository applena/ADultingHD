import Foundation
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "DataStore")

/// Creating, switching, renaming and removing households.
extension DataStore {
    // MARK: - Multi-household management

    /// The caller must hold serialized workspace access. Split from the public
    /// commit helper so destructive flows can revalidate under that access and
    /// then use the same snapshot-install boundary.
    private func performHouseholdTransitionWhileSerialized(
        _ transition: HouseholdWorkspaceStore.Transition
    ) async {
        let removed = transition.removedID.flatMap { id in householdIndex.households.first { $0.id == id } }
        let removesFlatFiles = removed.map { flatFilesBelong(toOneOf: [$0.id]) } ?? false
        // Before the index changes: once a household is unlisted, any copy of
        // its history left in the global file would load again after a crash.
        if let removed { await eraseHistory(of: removed.id) }
        let snapshot = await householdWorkspaceStore.commit(
            transition,
            to: householdIndex,
            profile: missingCloudData.profile ? nil : profile
        )
        await refreshMissingCloudData(for: snapshot.householdIndex)
        if let destination = snapshot.householdIndex.activeHousehold, destination.isCloudBacked {
            _ = await cloudSync.syncState(for: destination.id)
        }
        editHouseholdIndex { $0 = snapshot.householdIndex }
        if case .loaded(let loadedTasks, let loadedStock) = snapshot.workspaceUpdate {
            tasks = loadedTasks
            supplyStock = loadedStock
            householdActivityFeed = []
            celebrationQueue = []
            detectNameClashInJoinedHouseholds()
            updateWidgetData()
            notificationManager?.reconcileTaskReminders()
        }
        if let removed {
            if removesFlatFiles { await store.deleteMigratedFlatFiles() }
            await ckSync.forgetZoneCache(for: removed)
            cloudSync.forget(householdID: removed.id)
            lostAccessHouseholdIDs.remove(removed.id)
            cloudSyncProblems[removed.id] = nil
        }
    }

    /// Drops every member's completions in a household being removed, in
    /// memory and on disk, including the global, iCloud-mirrored file.
    private func eraseHistory(of removedID: UUID) async {
        Self.eraseHistory(of: [removedID], from: &completions, keepingActiveDaysIn: &profile)
        // Even with nothing loaded for it: a stale global copy, ignored while
        // the household had its own file, would otherwise load again.
        await saveCurrentWorkspaceWhileSerialized(enqueuesCloudPush: false)
    }

    /// Removing a household promises to leave the streak alone, and streaks
    /// are recomputed from history, so the user's own active days are kept.
    /// Save the profile before the completions, so a crash loses no days.
    static func eraseHistory(
        of removedIDs: Set<UUID>, from completions: inout [TaskCompletion], keepingActiveDaysIn profile: inout UserProfile
    ) {
        let removed = completions.filter { $0.householdId.map(removedIDs.contains) ?? false }
        let ownDays = removed.filter { $0.isBy(profile.id) }.map(\.completedAt)
        if !ownDays.isEmpty {
            profile.retainedActiveDays = Recurrence.onePerDay(profile.retainedActiveDays + ownDays)
        }
        completions.removeAll { $0.householdId.map(removedIDs.contains) ?? false }
    }

    /// A household removed on another of the user's devices, or here while
    /// iCloud was stalled, still has files and a cached zone on this device.
    /// Runs once per launch for each household, or again until it succeeds.
    func eraseHouseholdsRemovedElsewhere(in index: HouseholdIndex) async {
        let removed = index.householdIDsToErase.subtracting(erasedHouseholdIDs)
        guard !removed.isEmpty else { return }
        if flatFilesBelong(toOneOf: removed) { await store.deleteMigratedFlatFiles() }
        for id in removed where await store.deleteHouseholdDirectory(id) { erasedHouseholdIDs.insert(id) }
        // A joined household's zone can't be told from its id. Dropping the
        // cache of one that is merely missing costs only a full fetch.
        await ckSync.forgetZoneCaches(except: index.households)
        for id in removed {
            cloudSync.forget(householdID: id)
            lostAccessHouseholdIDs.remove(id)
            cloudSyncProblems[id] = nil
        }
    }

    /// A device that adopted the migrated household never saved its id. Save
    /// it while the household is listed: after a removal elsewhere, a cold
    /// launch has nothing else to know the flat files by.
    func rememberMigratedHousehold(in index: HouseholdIndex) {
        guard defaults.string(forKey: PrefKey.defaultHouseholdId) == nil,
              let migrated = index.households.first(where: Self.cameFromFlatFiles) else { return }
        defaults.set(migrated.id.uuidString, forKey: PrefKey.defaultHouseholdId)
    }

    /// Migration's household reuses the legacy zone. So does a joined
    /// household whose owner migrated, which isn't this user's.
    private static func cameFromFlatFiles(_ household: Household) -> Bool {
        household.ownerIsCurrentUser && household.zoneName == ZoneName.household
    }

    /// The flat files from before households belong to the one migration
    /// created, known by this device's saved id or its reused zone.
    private func flatFilesBelong(toOneOf removed: Set<UUID>) -> Bool {
        if let migrated = defaults.string(forKey: PrefKey.defaultHouseholdId).flatMap(UUID.init(uuidString:)),
           removed.contains(migrated) { return true }
        return householdIndex.households.contains { removed.contains($0.id) && Self.cameFromFlatFiles($0) }
    }

    /// Creates a new household and makes it active. UI gates this on Pro for
    /// the 2nd+ household. Starts with no tasks — the built-in catalog is
    /// only offered during onboarding.
    func createHousehold(name: String) async {
        await withCurrentWorkspace {
            let household = newLocalHousehold(named: name.isEmpty ? "New Household" : name)
            await performHouseholdTransitionWhileSerialized(.upsertAndActivate(household))
            logger.info("🏠 Created household '\(name, privacy: .private)' \(household.id.uuidString, privacy: .public)")
        }
    }

    /// A new household this user owns, with only them in it. An unnamed one
    /// is a fresh start, replaceable by a later invite like the first-launch
    /// household.
    private func newLocalHousehold(named name: String? = nil) -> Household {
        Household.newLocal(name: name ?? Household.defaultName, members: [profile], isOnboardingBootstrap: name == nil)
    }

    /// The active household is someone else's and there is another one to
    /// bring chores from.
    var canBringChoresIntoActiveHousehold: Bool {
        !activeHousehold.ownerIsCurrentUser
            && !householdMergeSources(excluding: activeHouseholdId).isEmpty
    }

    /// Immediately leaves an already-accepted shared household and starts a
    /// fresh local one for onboarding. Local state changes first so choosing
    /// "create my own" never depends on network availability; CloudKit
    /// participant cleanup continues best-effort afterward.
    func leaveJoinedHouseholdForOnboarding() async {
        let expectedHouseholdID = activeHouseholdId
        let joined = await withCurrentWorkspace { () -> Household? in
            let joined = activeHousehold
            guard joined.id == expectedHouseholdID, !joined.ownerIsCurrentUser else { return nil }
            await performHouseholdTransitionWhileSerialized(
                HouseholdWorkspaceStore.leaving(joined.id, from: householdIndex, fresh: newLocalHousehold())
            )
            pendingNameClash = nil
            return joined
        }
        guard let joined else { return }
        logger.info("🏠 Left joined household locally and switched to a local onboarding household")
        cleanCloudKitAfterLocalRemoval(of: joined)
    }

    func cleanCloudKitAfterLocalRemoval(of household: Household) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.removeCloudKitDataBeforeLocalDeletion(from: [household])
            } catch {
                logger.warning("🏠 Deferred household cleanup failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func switchHousehold(to id: UUID) async {
        await withCurrentWorkspace {
            guard householdIndex.households.contains(where: { $0.id == id }) else { return }
            guard id != activeHouseholdId else { return }
            // Persist current household's state before swapping so nothing is lost.
            await saveCurrentWorkspaceWhileSerialized()
            await performHouseholdTransitionWhileSerialized(.activate(id))
            logger.info("🏠 Switched to household \(id.uuidString, privacy: .public)")
        }
        await resumeHouseholdSharing()
    }

    /// The user already has data here (a returning user, a reinstall, or
    /// data that synced down), so first-run setup must not run.
    var hasExistingUserData: Bool {
        !tasks.isEmpty || !completions.isEmpty || profile.totalXP > 0
    }

    /// The active household is still the untouched one created at first
    /// launch: owned, unshared, alone, and empty. Only such a household may be
    /// renamed by onboarding.
    var activeHouseholdIsUntouchedBootstrap: Bool {
        let household = activeHousehold
        return !household.isCloudBacked && household.members.count <= 1 && !hasExistingUserData && !missingCloudData.any
    }

    func renameActiveProfile(to newName: String) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != profile.name else { return }
            profile.name = trimmed
            await saveCurrentWorkspaceWhileSerialized()
            detectNameClashInJoinedHouseholds()
        }
    }

    /// Whether another member of the active household already uses a display
    /// name. Onboarding and clash resolution share this policy so whitespace
    /// and case handling cannot drift between the prompt and persistence.
    func isProfileNameTakenInActiveHousehold(_ candidate: String) -> Bool {
        household(activeHousehold, hasMemberNamed: candidate, excluding: profile.id)
    }

    func household(_ household: Household, hasMemberNamed candidate: String, excluding profileID: UUID) -> Bool {
        let normalizedCandidate = candidate.nameKey
        guard !normalizedCandidate.isEmpty else { return false }
        return household.members.contains { member in
            member.id != profileID && member.name.nameKey == normalizedCandidate
        }
    }

    func renameHousehold(_ id: UUID, to newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await withCurrentWorkspace {
            guard let renamed = HouseholdWorkspaceStore.renaming(id, to: trimmed, in: householdIndex) else { return }
            editHouseholdIndex { $0 = renamed }
            await store.saveHouseholdIndex(renamed)
        }
    }

    /// Onboarding names the first-launch household "<Name>'s Home". It stays
    /// the replaceable bootstrap, so a later invite still doesn't leave a
    /// stray household behind. Any other household keeps its own name.
    func nameOnboardingHousehold(for playerName: String) async {
        let trimmed = playerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await withCurrentWorkspace {
            guard isLocallyPristineOnboardingBootstrap(activeHousehold),
                  let renamed = HouseholdWorkspaceStore.renaming(
                      activeHouseholdId, to: "\(trimmed)'s Home", in: householdIndex, keepsBootstrap: true
                  ) else { return }
            editHouseholdIndex { $0 = renamed }
            await store.saveHouseholdIndex(renamed)
        }
    }

    /// Delete (or leave) a household. If it was active, switch to another
    /// one; if it was the last, start over in a new empty household.
    func deleteHousehold(_ id: UUID) async throws {
        try await withCurrentWorkspace {
            guard let target = householdIndex.households.first(where: { $0.id == id }) else { return }

            // Remove the server-side share before deleting the local row.
            // Owner deletion revokes every collaborator; joined-household
            // deletion removes only this device's participation, which is
            // already gone when access was lost.
            do {
                try await removeCloudKitDataBeforeLocalDeletion(from: [target])
            } catch where lostAccessHouseholdIDs.contains(id) {
                // Nothing left to clean up on a share this user lost.
            }
            await loadCloudChangesWhileSerialized()
            await performHouseholdTransitionWhileSerialized(
                HouseholdWorkspaceStore.deleting(id, from: householdIndex, fresh: newLocalHousehold())
            )
            logger.info("🏠 Deleted household \(id.uuidString, privacy: .public)")
        }
    }

    /// Keeps a joined household this user lost access to as a private
    /// household they own, with its tasks and history.
    func keepPrivateCopy(of id: UUID) async {
        await withCurrentWorkspace {
            guard let position = householdIndex.households.firstIndex(where: { $0.id == id }) else { return }
            await ckSync.forgetZoneCache(for: householdIndex.households[position])
            editHouseholdIndex { $0.households[position].detachFromCloud() }
            lostAccessHouseholdIDs.remove(id)
            cloudSyncProblems[id] = nil
            let hadSharedRecords = await cloudSync.hasReceivedZone(of: id)
            await cloudSync.forgetMirror(of: id)
            await cloudSync.updateSyncState(for: id) { $0 = CloudSyncState() }
            await saveSharingChangeWhileSerialized(of: id, hadSharedRecords: hadSharedRecords)
            logger.info("🏠 Kept a private copy of household \(id.uuidString, privacy: .public)")
        }
    }

    func listHouseholds() -> [Household] {
        householdIndex.households
    }
}
