import SwiftUI

/// Says when a shared household isn't syncing, with a retry. Shows nothing
/// while sync is healthy.
struct CloudSyncProblemRow: View {
    @Environment(DataStore.self) private var dataStore
    @State private var isRetrying = false

    var body: some View {
        if let problem = dataStore.cloudSyncProblem {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.icloud")
                    .foregroundStyle(Theme.warningRed)
                    .accessibilityHidden(true)
                Text(problem.message)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(isRetrying ? "Retrying…" : "Retry") {
                    isRetrying = true
                    Task {
                        _ = await dataStore.syncNow()
                        isRetrying = false
                    }
                }
                .disabled(isRetrying)
            }
        }
    }
}
