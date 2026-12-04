import SwiftUI

/// Onboarding's last step, on the real dashboard: point at the complete
/// button until the first chore is done, then explain what it earned once.
struct FirstChoreCoachCard: View {
    @Environment(DataStore.self) private var dataStore
    @AppStorage(PrefKey.firstChoreCoachPending) private var isPending = false

    var body: some View {
        if isPending {
            let profile = dataStore.profile
            if profile.totalTasksCompleted == 0 {
                if !dataStore.dueTasks.isEmpty { coachMark }
            } else {
                firstRewardExplainer(profile)
            }
        }
    }

    private var coachMark: some View {
        card {
            Label("Finish your first chore", systemImage: "hand.point.down.fill")
                .font(.headline)
                .foregroundStyle(Theme.hearthGold)
            Text("Tap \(Image(systemName: "checkmark.circle")) beside a chore below when it's done to earn your first XP.")
                .font(.subheadline)
            Button("Skip") { isPending = false }
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("first-chore-coach-skip")
        }
        .accessibilityIdentifier("first-chore-coach")
    }

    private func firstRewardExplainer(_ profile: UserProfile) -> some View {
        let earned = profile.totalXP
        let toNextLevel = max(profile.xpForNextLevel - profile.totalXP, 0)
        return card {
            Label("First chore done!", systemImage: "star.fill")
                .font(.headline)
                .foregroundStyle(Theme.hearthGold)
            VStack(alignment: .leading, spacing: 6) {
                Label("You earned \(earned) XP. Every chore earns XP; harder and rarer ones earn more.", systemImage: "star")
                Label("Your streak is \(profile.currentStreak) \(profile.currentStreak == 1 ? "day" : "days"). Finish a chore each day to grow it and earn bonus XP.", systemImage: "flame")
                Label("You're level \(profile.level). \(toNextLevel) more XP to level \(profile.level + 1).", systemImage: "arrow.up.circle")
            }
            .font(.subheadline)
            Button("Got it") { isPending = false }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("first-chore-explainer-done")
        }
        .accessibilityIdentifier("first-chore-explainer")
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Theme.adventureBlue.opacity(0.55), in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.cornerRadius)
                    .strokeBorder(Theme.hearthGold.opacity(0.6), lineWidth: 1.5)
            }
            .accessibilityElement(children: .contain)
    }
}

/// "Share the load": the dashboard's invite prompt for an owner who lives
/// alone in the app so far. Dismissible; the Household screen keeps the
/// permanent Invite button.
struct InviteSomeoneCard: View {
    @Environment(DataStore.self) private var dataStore
    @AppStorage(PrefKey.inviteCardDismissed) private var isDismissed = false
    @AppStorage(PrefKey.firstChoreCoachPending) private var coachPending = false
    @State private var sharePresentation = HouseholdSharePresentation()

    var body: some View {
        let household = dataStore.activeHousehold
        if Features.cloudKitSharing, !isDismissed, !coachPending,
           household.ownerIsCurrentUser, household.members.count <= 1 {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Share the load", systemImage: "person.2.fill")
                        .font(.headline)
                    Spacer()
                    Button {
                        isDismissed = true
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
                    .accessibilityIdentifier("invite-card-dismiss")
                }
                Text("Invite someone you live with to split chores and compete on the leaderboard.")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                HouseholdInviteButton(sharePresentation: sharePresentation)
            }
            .padding(14)
            .background(Theme.adventureBlue.opacity(0.35), in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
            .householdShareSheet(sharePresentation)
            .accessibilityIdentifier("invite-card")
        }
    }
}
