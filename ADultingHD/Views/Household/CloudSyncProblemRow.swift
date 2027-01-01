import SwiftUI

/// Says when a shared household isn't syncing, with a retry, or, when this
/// user lost access to it, a way to keep a private copy or remove it. Shows
/// nothing while sync is healthy.
struct CloudSyncProblemRow: View {
    @Environment(DataStore.self) private var dataStore
    @State private var isWorking = false
    @State private var confirmRemove = false
    @State private var removeError: String?

    var body: some View {
        if let message = dataStore.activeSyncProblemMessage {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.icloud")
                        .foregroundStyle(Theme.warningRed)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !dataStore.activeHouseholdLostAccess {
                        Button(isWorking ? "Retrying…" : "Retry") {
                            run { _ = await dataStore.syncNow() }
                        }
                        .disabled(isWorking)
                    }
                }
                if dataStore.activeHouseholdLostAccess {
                    HStack {
                        Button("Keep a private copy") {
                            let id = dataStore.activeHouseholdId
                            run { await dataStore.keepPrivateCopy(of: id) }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Remove", role: .destructive) { confirmRemove = true }
                            .buttonStyle(.bordered)
                    }
                    .disabled(isWorking)
                    if let removeError {
                        Text(removeError).font(.caption).foregroundStyle(Theme.warningRed)
                    }
                }
            }
            .confirmationDialog(
                "Remove \(dataStore.activeHousehold.name)?",
                isPresented: $confirmRemove, titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    let id = dataStore.activeHouseholdId
                    run {
                        do {
                            try await dataStore.deleteHousehold(id)
                        } catch {
                            removeError = error.localizedDescription
                        }
                    }
                }
            } message: {
                Text("Its chores and history are deleted from all your devices. To keep them, choose Keep a private copy instead.")
            }
        }
    }

    private func run(_ operation: @escaping @MainActor () async -> Void) {
        isWorking = true
        removeError = nil
        Task {
            await operation()
            isWorking = false
        }
    }
}
