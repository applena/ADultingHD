import SwiftUI

/// One member's place on a leaderboard: rank, avatar, name with its badges,
/// an optional subtitle, and the caller's score on the trailing edge.
struct LeaderboardRow<Score: View>: View {
    @Environment(DataStore.self) private var dataStore

    let rank: Int
    let member: UserProfile
    /// Draws the rank in gold; by default only first place.
    var isLeader: Bool?
    /// The crown's accessibility label; nil shows no crown.
    var crown: String?
    var subtitle: String?
    @ViewBuilder var score: () -> Score

    var body: some View {
        let isCurrentUser = member.id == dataStore.profile.id
        HStack(spacing: 12) {
            Text("\(rank)")
                .font(.headline)
                .foregroundStyle(isLeader ?? (rank == 1) ? Theme.xpGold : .secondary)
                .frame(minWidth: 24)

            CompactAvatarView(avatarState: member.avatarState, size: 40, isCurrentUser: isCurrentUser)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(member.name)
                        .font(.subheadline.weight(.medium))
                    if let crown {
                        Image(systemName: "crown.fill")
                            .foregroundStyle(Theme.xpGold)
                            .accessibilityLabel(crown)
                    }
                    if isCurrentUser {
                        CapsuleBadge("YOU", color: Theme.levelPurple)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            score()
        }
        .padding(.vertical, 4)
    }
}
