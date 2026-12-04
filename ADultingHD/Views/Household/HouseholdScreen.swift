import SwiftUI

/// The one place to manage your household: who's in it, invite, rename,
/// leave or delete, bring chores over, and switch between households.
/// Everything about the household you're in is free; Pro adds more
/// households.
struct HouseholdScreen: View {
    @Environment(DataStore.self) private var dataStore

    @State private var renameTarget: Household?
    @State private var renameText: String = ""
    @State private var deleteTarget: Household?
    @State private var deleteFailure: (title: String, message: String)?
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
                if dataStore.canBringChoresIntoActiveHousehold {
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
                    Label(active.removalTitle, systemImage: active.removalIcon)
                }
            }

            Section("Your Households") {
                ForEach(households) { household in
                    householdRow(household)
                }
                CreateHouseholdButton(title: "Create New Household", systemImage: "plus.circle.fill")
            }
        }
        .navigationTitle("Household")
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
            Button(target.removalTitle, role: .destructive) {
                Task {
                    do {
                        try await dataStore.deleteHousehold(target.id)
                    } catch {
                        deleteFailure = (
                            target.ownerIsCurrentUser ? "Couldn't delete household" : "Couldn't leave household",
                            householdShareDiagnostic(for: error, context: .remove).message
                        )
                    }
                }
                deleteTarget = nil
            }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: { target in
            let isLast = households.count == 1
            let fresh = isLast ? " You'll start over in a new, empty household." : ""
            if target.ownerIsCurrentUser {
                Text("This permanently deletes the household's data and removes everyone from it. Your XP, level, and streak are unaffected.\(fresh)")
            } else {
                Text("This removes your access to the shared household and deletes its data on this device. The owner's household is unchanged.\(fresh)")
            }
        }
        .alert(deleteFailure?.title ?? "", isPresented: Binding(
            get: { deleteFailure != nil },
            set: { if !$0 { deleteFailure = nil } }
        )) {
            Button("OK", role: .cancel) { deleteFailure = nil }
        } message: {
            Text(deleteFailure?.message ?? "")
        }
        .householdShareSheet(sharePresentation)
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
                HouseholdInviteButton(sharePresentation: sharePresentation)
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
                    if isActive { badge("ACTIVE", color: Theme.accentFill) }
                    if !household.ownerIsCurrentUser { badge("SHARED", color: Theme.levelPurple) }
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
                if household.ownerIsCurrentUser {
                    Button {
                        renameText = household.name
                        renameTarget = household
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                }
                if !isActive {
                    Button(role: .destructive) {
                        deleteTarget = household
                    } label: {
                        Label(household.removalTitle, systemImage: household.removalIcon)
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

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color, in: Capsule())
    }
}

private extension Household {
    /// Owners delete a household; everyone else leaves it.
    var removalTitle: String { ownerIsCurrentUser ? "Delete Household" : "Leave Household" }
    var removalIcon: String { ownerIsCurrentUser ? "trash" : "rectangle.portrait.and.arrow.right" }
}
