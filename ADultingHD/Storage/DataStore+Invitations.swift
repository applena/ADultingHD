import Foundation
import CloudKit
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "DataStore")

/// Staging, accepting and declining household invitations, and the join
/// that follows.
extension DataStore {
    /// Resume an existing membership after launch, foregrounding, or a switch.
    /// The signed-runtime check lives in CloudKitSync, before container creation.
    func resumeHouseholdSharing() async {
        guard isLoaded,
              householdIndex.households.contains(where: \.isCloudBacked) else { return }
        await ckSync.setup()
        guard ckSync.isAvailable else {
            cloudSyncProblems[activeHouseholdId] = .iCloudUnavailable
            return
        }
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        AppDelegate.registerForRemoteNotifications()
        for household in householdIndex.households where household.isCloudBacked {
            await ckSync.setupSubscriptions(for: household)
        }
        await pullFromCloudKit()
        await retryInactiveHouseholdPushes()
    }

    func stageIncomingHouseholdShare(url: URL) async {
        do {
            let metadata = try await ckSync.fetchShareMetadata(from: url)
            stageIncomingHouseholdShare(metadata)
        } catch {
            invitationLinkError = householdShareDiagnostic(for: error, context: .openInvite)
        }
    }

    /// Delivery only stages an invitation. No participant acceptance or local
    /// workspace change happens before the recipient chooses an action.
    func stageIncomingHouseholdShare(_ metadata: CKShare.Metadata) {
        guard metadata.containerIdentifier == CloudConfig.containerID else {
            invitationLinkError = HouseholdShareDiagnostic(
                message: "This invitation is for a different app.",
                code: "INV-OTHER-APP",
                technicalDetails: "Container: \(metadata.containerIdentifier)"
            )
            return
        }
        guard defaults.bool(forKey: PrefKey.hasCompletedOnboarding) else {
            stagePendingOnboardingShare(metadata)
            return
        }
        let info = ckSync.shareInfo(from: metadata)
        if metadata.participantRole == .owner {
            guard let owned = householdIndex.households.first(where: { $0.ownerIsCurrentUser && $0.zoneName == info.zoneName }) else {
                invitationLinkError = HouseholdShareDiagnostic(
                    message: "This is an invitation to a home you own. Open it on the invited person’s device.",
                    code: "INV-OWNER",
                    technicalDetails: "Zone: \(info.zoneName)"
                )
                return
            }
            stageHouseholdInvitation(info: info, existingHouseholdID: owned.id) { info }
        } else {
            stageHouseholdInvitation(info: info) { [ckSync] in
                try await ckSync.acceptShare(from: metadata)
            }
        }
    }

    /// The acceptance closure is a CloudKit boundary; tests supply a controlled
    /// response while exercising the real queue, workspace, and merge lifecycle.
    func stageHouseholdInvitation(
        info: HouseholdShareInfo,
        existingHouseholdID: UUID? = nil,
        accept: @escaping @MainActor () async throws -> HouseholdShareInfo
    ) {
        invitations.stage(PendingHouseholdInvitation(
            id: info.invitationID,
            householdName: info.title,
            inviterName: info.inviterName,
            existingHouseholdID: existingHouseholdID ?? householdForShare(info)?.id,
            info: info,
            accept: accept
        ))
    }

    var invitationMergeSources: [Household] {
        if invitedOwnedHousehold != nil { return [] }
        return householdMergeSources(excluding: pendingHouseholdInvitation?.existingHouseholdID)
    }

    /// Hide only the live, empty onboarding bootstrap. If iCloud restores
    /// chores into it, it becomes an eligible source without losing those chores.
    var onboardingMergeSources: [Household] {
        householdMergeSources(excluding: pristineOnboardingBootstrapID)
    }

    private var invitedOwnedHousehold: Household? {
        guard let id = pendingHouseholdInvitation?.existingHouseholdID else { return nil }
        return householdIndex.households.first { $0.id == id && $0.ownerIsCurrentUser }
    }

    func householdMergeSources(excluding destinationID: UUID? = nil) -> [Household] {
        householdIndex.households.filter { $0.ownerIsCurrentUser && $0.id != destinationID }
    }

    /// Joining and bringing existing chores are separate choices. This reuses
    /// the invitation transaction so a later merge has the same retry guarantees.
    func mergeChores(from sourceID: UUID, into destinationID: UUID) async throws {
        try await invitations.join {
            guard let destination = householdIndex.households.first(where: { $0.id == destinationID }),
                  !destination.ownerIsCurrentUser,
                  let owner = destination.ownerUserRecordName,
                  let share = destination.shareRecordName else {
                throw IncomingHouseholdShareError.mergeDestinationUnavailable
            }
            let info = HouseholdShareInfo(
                shareRecordName: share, zoneName: destination.zoneName,
                ownerUserRecordName: owner, title: destination.name, inviterName: destination.inviterName
            )
            try await registerJoinedHousehold(
                info: info, accept: { info }, commit: .preserveHouseholds,
                mergeFrom: sourceID, existingHouseholdID: destinationID
            )
        }
    }

    func declinePendingHouseholdInvitation() {
        invitations.decline()
    }

    func acceptPendingHouseholdInvitation(id: String, mergeFrom sourceID: UUID? = nil) async throws {
        try await invitations.join {
            guard let invitation = pendingHouseholdInvitation, invitation.id == id else {
                throw IncomingHouseholdShareError.missingPendingShare
            }
            if let existing = invitedOwnedHousehold {
                await switchHousehold(to: existing.id)
            } else {
                try await registerJoinedHousehold(
                    info: invitation.info, accept: invitation.accept,
                    commit: .preserveHouseholds, mergeFrom: sourceID
                )
            }
            invitations.finish(id)
        }
    }

    /// Stages an incoming household without calling `CKContainer.accept`, so
    /// first-time users can review it or choose to create their own household.
    func stagePendingOnboardingShare(_ metadata: CKShare.Metadata) {
        let info = ckSync.shareInfo(from: metadata)
        invitations.stageOnboarding(PendingOnboardingShare(
            id: info.invitationID,
            householdName: info.title,
            inviterName: info.inviterName,
            bootstrapHouseholdID: pristineOnboardingBootstrapID,
            metadata: metadata
        ))
        logger.info("🏠 Staged first-launch invite for '\(info.title, privacy: .private)' pending onboarding choice")
    }

    /// Commit the staged first-launch invite after the recipient supplies the
    /// display name household members will see.
    func acceptPendingOnboardingShare(id: String, displayName: String, mergeFrom sourceID: UUID? = nil) async throws {
        try await invitations.join {
            guard let pendingOnboardingShare, pendingOnboardingShare.id == id else {
                throw IncomingHouseholdShareError.missingPendingShare
            }
            let bootstrapHousehold = sourceID == nil ? await replaceableOnboardingBootstrap(
                withID: pendingOnboardingShare.bootstrapHouseholdID
            ) : nil
            if let bootstrapHousehold {
                try await registerJoinedHousehold(
                    from: pendingOnboardingShare.metadata,
                    commit: .replaceBootstrap(bootstrapHousehold.id)
                )
            } else {
                try await registerJoinedHousehold(
                    from: pendingOnboardingShare.metadata, commit: .preserveHouseholds, mergeFrom: sourceID
                )
            }
            await renameActiveProfile(to: displayName)
            invitations.clearOnboarding(pendingOnboardingShare.id)
        }
    }

    private var pristineOnboardingBootstrapID: UUID? {
        let household = activeHousehold
        return isLocallyPristineOnboardingBootstrap(household) ? household.id : nil
    }

    func isLocallyPristineOnboardingBootstrap(_ household: Household) -> Bool {
        household.id == activeHouseholdId
            && household.ownerIsCurrentUser
            && household.isOnboardingBootstrap
            && household.shareRecordName == nil
            && household.members.count <= 1
            && tasks.isEmpty
            && supplyStock.isEmpty
            && !missingCloudData.household
    }

    /// Fail closed before deleting the bootstrap: legacy shared households may
    /// have no persisted shareRecordName, so local fields alone cannot prove
    /// there are no collaborators. Joining already requires CloudKit; use that
    /// same online session for a read-only share check before replacement.
    private func replaceableOnboardingBootstrap(withID bootstrapID: UUID?) async -> Household? {
        guard let bootstrapID,
              let household = householdIndex.households.first(where: { $0.id == bootstrapID }),
              isLocallyPristineOnboardingBootstrap(household) else {
            return nil
        }
        await ckSync.setup()
        guard ckSync.isAvailable,
              let hasExistingShare = try? await ckSync.hasExistingShare(for: household),
              !hasExistingShare else {
            return nil
        }
        return household
    }

    /// Drop a staged invite without ever accepting CloudKit participation.
    /// The fresh local household remains active for the default onboarding.
    func declinePendingOnboardingShare() {
        invitations.clearOnboarding()
    }

    /// Handle acceptance of a CKShare invite. Creates a new local `Household`
    /// row pointing at the inviter's shared zone, switches to it, and pulls
    /// its data. Idempotent — re-accepting a share for a zone we already
    /// joined just switches to that existing row.
    private enum JoinedHouseholdCommit {
        case preserveHouseholds
        case replaceBootstrap(UUID)
    }

    private struct JoinedHouseholdRegistration {
        let joined: Household
        let removedBootstrap: Household?
    }

    private func registerJoinedHousehold(
        from metadata: CKShare.Metadata,
        commit: JoinedHouseholdCommit,
        mergeFrom sourceID: UUID? = nil
    ) async throws {
        guard metadata.containerIdentifier == CloudConfig.containerID else {
            throw IncomingHouseholdShareError.sharingUnavailable
        }
        try await registerJoinedHousehold(
            info: ckSync.shareInfo(from: metadata),
            accept: { [ckSync] in try await ckSync.acceptShare(from: metadata) },
            commit: commit, mergeFrom: sourceID
        )
    }

    private func householdForShare(_ info: HouseholdShareInfo) -> Household? {
        householdIndex.households.first {
            !$0.ownerIsCurrentUser && $0.zoneName == info.zoneName
                && $0.ownerUserRecordName == info.ownerUserRecordName
        }
    }

    /// The owned home whose chores the user is bringing along, if any.
    private func mergeSource(_ sourceID: UUID?, into destinationID: UUID?) throws -> Household? {
        guard let sourceID else { return nil }
        guard let source = householdIndex.households.first(where: { $0.id == sourceID }),
              source.ownerIsCurrentUser, source.id != destinationID else {
            throw IncomingHouseholdShareError.mergeSourceUnavailable
        }
        return source
    }

    private func registerJoinedHousehold(
        info: HouseholdShareInfo,
        accept: @MainActor () async throws -> HouseholdShareInfo,
        commit: JoinedHouseholdCommit,
        mergeFrom sourceID: UUID? = nil,
        existingHouseholdID: UUID? = nil
    ) async throws {
        try await invitationClient.prepare()
        // Serialize from source selection through commit, including network
        // suspension. A concurrent switch/edit cannot redirect a merge.
        try await withCurrentWorkspace {
            try await store.requireReconciledIndexForInvitation()
            let currentJoined = householdForShare(info)
            if let existingHouseholdID, currentJoined?.id != existingHouseholdID {
                throw IncomingHouseholdShareError.mergeDestinationUnavailable
            }
            var source = try mergeSource(sourceID, into: currentJoined?.id)
            await saveCurrentWorkspaceWhileSerialized()
            try await store.saveWorkspaceReliably(tasks: tasks, supplyStock: supplyStock, for: activeHouseholdId,
                                                  mirror: householdIndex.taskMirror(for: activeHouseholdId))
            let invitationID = info.invitationID
            let accepted = try await invitations.accepted(invitationID, accept: accept)
            var joined = householdForShare(accepted) ?? Household.newJoined(
                name: accepted.title, members: [profile], zoneName: accepted.zoneName,
                ownerUserRecordName: accepted.ownerUserRecordName, inviterName: accepted.inviterName
            )
            joined.shareRecordName = accepted.shareRecordName
            // Rejoining, or bringing chores into, a home already on this device:
            // its own changes land before the zone is read, as in any pull.
            await waitForCloudPushes()
            // A failed fetch leaves every local home and the invitation intact.
            let payload = try await invitationClient.fetch(joined)
            // Accepting and fetching took a while. Commit on top of what the
            // user's other devices have saved since, which may include this join.
            if await loadCloudChangesWhileSerialized() {
                let known = householdForShare(accepted)
                if let existingHouseholdID, known?.id != existingHouseholdID {
                    throw IncomingHouseholdShareError.mergeDestinationUnavailable
                }
                if let known {
                    joined = known
                    joined.shareRecordName = accepted.shareRecordName
                }
                source = try mergeSource(sourceID, into: joined.id)
            }
            let savedTasks = await store.loadTasks(for: joined.id, mirror: joined.taskMirror)
            let savedStock = await store.loadSupplyStock(
                for: joined.id,
                mirror: joined.taskMirror,
                sharedSupplies: Self.sharedSupplyNames(in: savedTasks)
            )
            let destination = CloudMerge.apply(
                payload,
                to: await cloudMergeInput(for: joined.id, tasks: savedTasks, supplyStock: savedStock),
                householdID: joined.id, currentProfileID: profile.id
            )
            var mergedTasks = destination.tasks
            var mergedStock = destination.supplyStock ?? savedStock
            if let source {
                let sourceTasks = source.id == activeHouseholdId ? tasks : await store.loadTasks(for: source.id, mirror: source.taskMirror)
                let sourceStock = source.id == activeHouseholdId
                    ? supplyStock
                    : await store.loadSupplyStock(
                        for: source.id,
                        mirror: source.taskMirror,
                        sharedSupplies: Self.sharedSupplyNames(in: sourceTasks)
                    )
                let merge = HouseholdMerge(
                    sourceTasks: sourceTasks, sourceStock: sourceStock,
                    destinationTasks: mergedTasks, destinationStock: mergedStock,
                    destinationMemberIDs: Set(payload.profiles.map(\.id)).union([profile.id])
                )
                mergedTasks = merge.tasks
                mergedStock = merge.supplyStock
                // Upload only additions; preserve the invited household's edits,
                // members, and history. Repeating the upload uses identical IDs.
                try await invitationClient.upload(merge.addedTasks, profile, joined)
            }
            try await store.saveWorkspaceReliably(tasks: mergedTasks, supplyStock: mergedStock, for: joined.id,
                                                  mirror: .privateOnly)
            let registration = try await commitAcceptedShareWhileSerialized(
                accepted, commit: commit, preparedHousehold: joined,
                tasks: mergedTasks, supplyStock: mergedStock
            )
            defaults.set(true, forKey: PrefKey.householdSharingEnabled)
            if ckSync.isAvailable {
                AppDelegate.registerForRemoteNotifications()
                await ckSync.setupSubscriptions(for: registration.joined)
            }
            await applyCloudKitPayloadWhileSerialized(payload, for: registration.joined)
            invitations.committed(invitationID)
            if let removedBootstrap = registration.removedBootstrap {
                cleanCloudKitAfterLocalRemoval(of: removedBootstrap)
            }
        }
    }

    /// Persist the complete registration before publishing its workspace. The
    /// caller holds serialized access and has already saved the destination.
    private func commitAcceptedShareWhileSerialized(
        _ info: HouseholdShareInfo,
        commit: JoinedHouseholdCommit,
        preparedHousehold: Household,
        tasks preparedTasks: [HouseholdTask],
        supplyStock preparedStock: [String: SupplyStock]
    ) async throws -> JoinedHouseholdRegistration {
        var joined = preparedHousehold
        joined.shareRecordName = info.shareRecordName
        joined.inviterName = info.inviterName ?? joined.inviterName
        var index = householdIndex
        var removedBootstrap: Household?
        if case .replaceBootstrap(let expectedID) = commit,
           let bootstrap = index.households.first(where: { $0.id == expectedID }),
           isLocallyPristineOnboardingBootstrap(bootstrap) {
            removedBootstrap = bootstrap
            index.removeHousehold(expectedID)
        }
        joined.upsertMember(profile)
        if let position = index.households.firstIndex(where: { $0.id == joined.id }) {
            index.households[position] = joined
        } else {
            index.households.append(joined)
        }
        index.activeHouseholdId = joined.id
        try await store.saveHouseholdIndexReliably(index)
        editHouseholdIndex { $0 = index }
        tasks = preparedTasks
        supplyStock = preparedStock
        householdActivityFeed = []
        celebrationQueue = []
        updateWidgetData()
        if let removedBootstrap { await store.deleteHouseholdDirectory(removedBootstrap.id) }
        return JoinedHouseholdRegistration(joined: joined, removedBootstrap: removedBootstrap)
    }

    /// After joining a shared household, surface a UI prompt if the current
    /// profile name matches an existing member's. Keeps leaderboards and
    /// activity attribution unambiguous.
    func detectNameClashInJoinedHouseholds() {
        pendingNameClash = nil
        let household = activeHousehold
        guard !household.ownerIsCurrentUser,
              self.household(household, hasMemberNamed: profile.name, excluding: profile.id) else { return }
        let others = household.members.filter { $0.id != profile.id }
        pendingNameClash = NameClash(
            householdName: household.name,
            existingNames: others.map { $0.name },
            currentName: profile.name
        )
    }

    /// Resolve the pending name clash by renaming the active profile to a
    /// unique value. No-op when the new name still collides.
    func resolveNameClash(with newName: String) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let clash = pendingNameClash else { return }
            guard !clash.existingNames.contains(where: {
                $0.nameKey == trimmed.nameKey
            }), !isProfileNameTakenInActiveHousehold(trimmed) else { return }
            profile.name = trimmed
            await saveCurrentWorkspaceWhileSerialized()
            detectNameClashInJoinedHouseholds()
        }
    }
}
