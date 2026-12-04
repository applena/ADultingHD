import SwiftUI

/// Invite someone to the active household, with the error (and its code to
/// copy) when preparing the share fails. Pair with `householdShareSheet`.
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
    }
}

/// Creates a household, or offers Pro when this would be a second one.
struct CreateHouseholdButton: View {
    @Environment(StoreManager.self) private var storeManager
    let title: String
    var systemImage = "plus"
    @State private var showCreateSheet = false
    @State private var showProUpgrade = false

    var body: some View {
        Button {
            if storeManager.isPro { showCreateSheet = true } else { showProUpgrade = true }
        } label: {
            if storeManager.isPro {
                Label(title, systemImage: systemImage)
            } else {
                Label("\(title) (Pro)", systemImage: "crown.fill")
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            CreateHouseholdSheet(isPresented: $showCreateSheet)
        }
        .sheet(isPresented: $showProUpgrade) {
            ProUpgradeView()
        }
    }
}
