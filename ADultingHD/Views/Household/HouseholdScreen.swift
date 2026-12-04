import SwiftUI

/// The one place to manage your household: who's in it, invite, rename,
/// leave or delete, bring chores over, and switch between households.
/// Everything about the household you're in is free; Pro adds more
/// households.
struct HouseholdScreen: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(StoreManager.self) private var storeManager

    @State private var renameTarget: Household?
    @State private var renameText: String = ""
    @State private var deleteTarget: Household?
    @State private var deleteError: String?
    @State private var deletionWasLeave = false
    @State private var showCreateSheet = false
    @State private var showProUpgrade = false
    @State private var mergeDestination: Household?
    @State private var sharePresentation = HouseholdSharePresentation()

    var body: some View {
        let households = dataStore.listHouseholds()
        let active = dataStore.activeHousehold

        return List {
            Section {
                ForEach(dataStore.householdProfiles) { member in
                    memberRow(member, in: active)
                }
            } header: {
                Text(active.name)
            } footer: {
                if let owner = active.inviterName, !active.ownerIsCurrentUser {
                    Text("\(owner) owns this household.")
                }
            }

            if Features.cloudKitSharing {
                inviteSection(for: active)
            }

            Section {
                if active.ownerIsCurrentUser {
                    Button {
                        renameText = active.name
                        renameTarget = active
                    } label: {
                        Label("Rename Household", systemImage: "pencil")
                    }
                }
                if Features.cloudKitSharing, !active.ownerIsCurrentUser,
                   !dataStore.householdMergeSources(excluding: active.id).isEmpty {
                    Button {
                        mergeDestination = active
                    } label: {
                        Label("Bring Chores From Another Household", systemImage: "arrow.triangle.merge")
                    }
                    .disabled(dataStore.isJoiningHousehold)
                }
                Button(role: .destructive) {
                    deleteTarget = active
                } label: {
                    Label(active.ownerIsCurrentUser ? "Delete Household" : "Leave Household",
                          systemImage: active.ownerIsCurrentUser ? "trash" : "rectangle.portrait.and.arrow.right")
                }
            }

            Section("Your Households") {
                ForEach(households) { household in
                    householdRow(household)
                }
                Button {
                    if storeManager.isPro { showCreateSheet = true } else { showProUpgrade = true }
                } label: {
                    if storeManager.isPro {
                        Label("Create New Household", systemImage: "plus.circle.fill")
                    } else {
                        Label("Create New Household (Pro)", systemImage: "crown.fill")
                    }
                }
            }
        }
        .navigationTitle("Household")
        .sheet(isPresented: $showCreateSheet) {
            CreateHouseholdSheet(isPresented: $showCreateSheet)
        }
        .sheet(isPresented: $showProUpgrade) {
            ProUpgradeView()
        }
        .sheet(item: $mergeDestination) { destination in
            HouseholdChoreMergeView(destination: destination)
        }
        .alert("Rename household", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        ), presenting: renameTarget) { target in
            TextField("Name", text: $renameText)
            Button("Save") {
                Task { await dataStore.renameHousehold(target.id, to: renameText) }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .confirmationDialog(
            deleteTarget.map { "\($0.ownerIsCurrentUser ? "Delete" : "Leave") \"\($0.name)\"?" } ?? "Remove household?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible,
            presenting: deleteTarget
        ) { target in
            Button(target.ownerIsCurrentUser ? "Delete Household" : "Leave Household", role: .destructive) {
                deletionWasLeave = !target.ownerIsCurrentUser
                Task {
                    do {
                        try await dataStore.deleteHousehold(target.id)
                    } catch {
                        deleteError = error.localizedDescription
                    }
                }
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: { target in
            let isLast = dataStore.listHouseholds().count == 1
            let fresh = isLast ? " You'll start over in a new, empty household." : ""
            if target.ownerIsCurrentUser {
                Text("This permanently deletes the household's data and removes everyone from it. Your XP, level, and streak are unaffected.\(fresh)")
            } else {
                Text("This removes your access to the shared household and deletes its data on this device. The owner's household is unchanged.\(fresh)")
            }
        }
        .alert(deletionWasLeave ? "Couldn't leave household" : "Couldn't delete household", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "The household could not be cleaned up.")
        }
        .sheet(item: sharePresentation.payloadBinding, onDismiss: {
            Task { await dataStore.reconcileShareAfterInvite() }
        }) { payload in
            CloudShareSheet(
                share: payload.share,
                container: payload.container,
                householdName: payload.householdName,
                onDismiss: sharePresentation.dismiss
            )
        }
    }

    private func memberRow(_ member: UserProfile, in household: Household) -> some View {
        let isMe = member.id == dataStore.profile.id
        return HStack(spacing: 10) {
            CompactAvatarView(avatarState: member.avatarState, size: 32, isCurrentUser: isMe)
            Text(isMe ? "\(member.name) (You)" : member.name)
            Spacer()
            if isMe && household.ownerIsCurrentUser {
                Text("Owner").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func inviteSection(for household: Household) -> some View {
        Section {
            if household.ownerIsCurrentUser {
                Button {
                    Task { await sharePresentation.prepare(using: dataStore) }
                } label: {
                    Label(sharePresentation.isPreparing ? "Preparing…" : "Invite Someone",
                          systemImage: "person.crop.circle.badge.plus")
                }
                .disabled(sharePresentation.isPreparing)
                .accessibilityIdentifier("household-invite")
                if let errorMessage = sharePresentation.errorMessage {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(Theme.warningRed)
                            .fixedSize(horizontal: false, vertical: true)
                        if let errorCode = sharePresentation.errorCode {
                            Text("Error code: \(errorCode)")
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Button {
                                sharePresentation.copyErrorDetails()
                            } label: {
                                Label("Copy error details", systemImage: "doc.on.doc")
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }
            } else {
                Label("Only \(household.inviterName ?? "the owner") can invite people.", systemImage: "person.crop.circle.badge.questionmark")
                    .foregroundStyle(.secondary)
            }
            if household.isCloudBacked {
                CloudSyncProblemRow()
            }
        } footer: {
            if household.ownerIsCurrentUser {
                Text("They'll see \(household.name) and can join it, or bring chores from a household they own.")
            }
        }
    }

    private func householdRow(_ household: Household) -> some View {
        let isActive = household.id == dataStore.activeHouseholdId
        return HStack(spacing: 12) {
            Image(systemName: household.ownerIsCurrentUser ? "house.fill" : "person.2.wave.2.fill")
                .foregroundStyle(isActive ? Theme.accent : .secondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(household.name)
                        .font(.subheadline.weight(.semibold))
                    if isActive {
                        Text("ACTIVE")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.accentFill, in: Capsule())
                    }
                    if !household.ownerIsCurrentUser {
                        Text("SHARED")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.levelPurple, in: Capsule())
                    }
                }
                Text("\(household.members.count) \(household.members.count == 1 ? "member" : "members")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Menu {
                if !isActive {
                    Button {
                        Task { await dataStore.switchHousehold(to: household.id) }
                    } label: {
                        Label("Switch to this household", systemImage: "arrow.left.arrow.right")
                    }
                }
                Button {
                    renameText = household.name
                    renameTarget = household
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                if household.id != dataStore.activeHouseholdId {
                    Button(role: .destructive) {
                        deleteTarget = household
                    } label: {
                        Label(
                            household.ownerIsCurrentUser ? "Delete Household" : "Leave Household",
                            systemImage: household.ownerIsCurrentUser ? "trash" : "rectangle.portrait.and.arrow.right"
                        )
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Options for \(household.name)")
        }
        .padding(.vertical, 4)
    }
}
