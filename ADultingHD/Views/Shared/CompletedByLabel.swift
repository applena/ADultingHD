import SwiftUI

/// "Done by" avatar and name on a completion, shown only in households
/// with more than one member.
struct CompletedByLabel: View {
    @Environment(DataStore.self) private var dataStore
    let completion: TaskCompletion

    var body: some View {
        if dataStore.hasMultipleAssignees, let member = dataStore.completer(of: completion) {
            let name = dataStore.displayName(of: member)
            HStack(spacing: 4) {
                CompactAvatarView(avatarState: member.avatarState, size: 16, isCurrentUser: member.id == dataStore.profile.id)
                Text(name)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Done by \(name)")
        }
    }
}
