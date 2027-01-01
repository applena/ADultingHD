import SwiftUI

/// Compact header control that displays the active household name and, when
/// tapped, opens a menu listing all known households plus a Pro-gated option
/// to create a new one. Place this in the main navigation toolbar (iOS) or
/// sidebar header (macOS).
struct HouseholdSwitcher: View {
    @Environment(DataStore.self) private var dataStore
    @State private var mergeDestination: Household?
    @State private var showHouseholdScreen = false
    @State private var showCreateSheet = false
    @State private var showProUpgrade = false

    var body: some View {
        Menu {
            ForEach(dataStore.listHouseholds()) { household in
                Button {
                    guard household.id != dataStore.activeHouseholdId else { return }
                    Task { await dataStore.switchHousehold(to: household.id) }
                } label: {
                    HStack {
                        Text(household.name)
                        if household.id == dataStore.activeHouseholdId {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Divider()

            Button {
                showHouseholdScreen = true
            } label: {
                Label("Manage Household…", systemImage: "person.2.badge.gearshape")
            }
            .accessibilityIdentifier("household-manage")

            if dataStore.canBringChoresIntoActiveHousehold {
                Button {
                    mergeDestination = dataStore.activeHousehold
                } label: {
                    Label("Bring chores into this home…", systemImage: "arrow.triangle.merge")
                }
                .disabled(dataStore.isJoiningHousehold)
                .accessibilityIdentifier("household-merge-chores")
            }

            CreateHouseholdButton(
                title: "New Household…",
                showCreateSheet: $showCreateSheet,
                showProUpgrade: $showProUpgrade
            )
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "house.fill")
                    .font(.caption)
                Text(dataStore.activeHousehold.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.caption2)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.15), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 260)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel("Switch household")
        .accessibilityValue(dataStore.activeHousehold.name)
        .accessibilityIdentifier("household-switcher")
        .sheet(item: $mergeDestination) { destination in
            HouseholdChoreMergeView(destination: destination)
        }
        .createHouseholdSheets(showCreateSheet: $showCreateSheet, showProUpgrade: $showProUpgrade)
        .sheet(isPresented: $showHouseholdScreen) {
            NavigationStack {
                HouseholdScreen()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showHouseholdScreen = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 520)
            #endif
        }
    }
}
