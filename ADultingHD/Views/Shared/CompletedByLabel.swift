import SwiftUI

/// "Done by" avatar and name on a completion, shown only in households
/// with more than one member.
struct CompletedByLabel: View {
    @Environment(DataStore.self) private var dataStore
    let completion: TaskCompletion

    var body: some View {
        if dataStore.hasMultipleAssignees, let member = dataStore.completer(of: completion) {
            let isMe = member.id == dataStore.profile.id
            HStack(spacing: 4) {
                CompactAvatarView(avatarState: member.avatarState, size: 16, isCurrentUser: isMe)
                Text(isMe ? "You" : member.name)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Done by \(isMe ? "you" : member.name)")
        }
    }
}
