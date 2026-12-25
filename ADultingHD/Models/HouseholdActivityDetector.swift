import Foundation

/// What changed for the other members of a household between two loads:
/// joins, level-ups, achievements, completions, and someone passing you on
/// the leaderboard. Pure; `DataStore` feeds it and posts the results.
enum HouseholdActivityDetector {
    struct Snapshot {
        var profiles: [UserProfile]
        var completionIDs: Set<UUID>
        /// The current user's 1-based leaderboard rank.
        var rank: Int?
    }

    /// - Parameters:
    ///   - members: every member's profile now, including the current user.
    ///   - leaderboard: members ranked by XP now.
    ///   - completions: completions now.
    static func activities(
        before: Snapshot,
        members: [UserProfile],
        leaderboard: [UserProfile],
        completions: [TaskCompletion],
        currentUser: UserProfile,
        now: Date
    ) -> [HouseholdActivity] {
        guard members.count > 1 else { return [] }

        let known = Dictionary(before.profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var activities: [HouseholdActivity] = []
        func add(_ member: UserProfile, _ event: HouseholdActivityEvent, at time: Date = now) {
            activities.append(HouseholdActivity(
                profileId: member.id, profileName: member.name,
                avatarState: member.avatarState, event: event, timestamp: time
            ))
        }

        for member in members where member.id != currentUser.id {
            guard let previous = known[member.id] else {
                add(member, .joinedHousehold)
                continue
            }
            // Skip members never seen with XP, so adding one isn't a level-up.
            guard previous.totalXP > 0 else { continue }

            if member.level > previous.level {
                add(member, .leveledUp(level: member.level))
            }
            let newAchievements = Set(member.unlockedAchievements).subtracting(previous.unlockedAchievements)
            if newAchievements.count == 1, let achievementID = newAchievements.first {
                let name = allAchievements.first { $0.id == achievementID }?.name ?? achievementID
                add(member, .achievementUnlocked(name: name))
            } else if newAchievements.count > 1 {
                add(member, .achievementsUnlocked(count: newAchievements.count))
            }
            let newCompletions = completions.filter {
                $0.profileId == member.id && !before.completionIDs.contains($0.id)
            }
            for completion in newCompletions.prefix(5) {
                add(member, .completedTask(name: completion.taskName, xp: completion.xpEarned), at: completion.completedAt)
            }
        }

        // Someone who was at or below your XP is now ranked above you.
        let rankNow = leaderboard.firstIndex(where: { $0.id == currentUser.id }).map { $0 + 1 }
        if let rankBefore = before.rank, let rankNow, rankNow > rankBefore {
            let passer = leaderboard.prefix(rankNow - 1).first { member in
                (known[member.id]?.totalXP ?? member.totalXP) <= currentUser.totalXP
            }
            if let passer { add(passer, .passedYou(newRank: rankNow)) }
        }
        return activities
    }
}
