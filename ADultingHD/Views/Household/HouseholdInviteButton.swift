import SwiftUI

/// Invite someone to the active household, with the error when preparing
/// the share fails. Pair with `householdShareSheet`.
struct HouseholdInviteButton: View {
    @Environment(DataStore.self) private var dataStore
    let sharePresentation: HouseholdSharePresentation

    var body: some View {
        Button {
            Task { await sharePresentation.prepare(using: dataStore) }
        } label: {
            Label(sharePresentation.isPreparing ? "Preparing…" : "Invite Someone",
                  systemImage: "person.crop.circle.badge.plus")
        }
        .disabled(sharePresentation.isPreparing)
        .accessibilityIdentifier("household-invite")
        Text("They'll see this household's chores and your past completions, including notes. Personal chores stay private.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let diagnostic = sharePresentation.diagnostic {
            HouseholdErrorDetails(diagnostic: diagnostic)
        }
    }
}

/// Creates a household, or offers Pro when this would be a second one.
/// The caller owns the bindings and attaches `.createHouseholdSheets(...)`
/// outside any `Menu`: a menu's content is torn down on tap, which takes
/// sheets declared inside it with it.
struct CreateHouseholdButton: View {
    @Environment(StoreManager.self) private var storeManager
    let title: String
    var systemImage = "plus"
    @Binding var showCreateSheet: Bool
    @Binding var showProUpgrade: Bool

    var body: some View {
        Button {
            if storeManager.unlocks(.households) { showCreateSheet = true } else { showProUpgrade = true }
        } label: {
            if storeManager.unlocks(.households) {
                Label(title, systemImage: systemImage)
            } else {
                Label("\(title) (Pro)", systemImage: "crown.fill")
            }
        }
    }
}

extension View {
    /// The sheets `CreateHouseholdButton` opens. Attach once per caller.
    func createHouseholdSheets(showCreateSheet: Binding<Bool>, showProUpgrade: Binding<Bool>) -> some View {
        sheet(isPresented: showCreateSheet) {
            CreateHouseholdSheet(isPresented: showCreateSheet)
        }
        .sheet(isPresented: showProUpgrade) {
            ProUpgradeView()
        }
    }
}
