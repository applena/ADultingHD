import Foundation

/// What changed for the other members of a household between two loads:
/// joins, level-ups, achievements, completions, and someone passing you on
/// the leaderboard. Pure; `DataStore` feeds it and posts the results.
enum HouseholdActivityDetector {
    struct Snapshot {
        var profiles: [UserProfile]
        var completionIDs: Set<UUID>
        /// The household's shared completions, which rank its leaderboard.
        var contributions: [TaskCompletion]
    }

    /// - Parameters:
    ///   - members: every member's profile now, including the current user.
    ///   - contributions: the household's shared completions now.
    ///   - completions: all completions now.
    static func activities(
        before: Snapshot,
        members: [UserProfile],
        contributions: [TaskCompletion],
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

        // Someone who was at or below your weekly XP is now ahead of you. Both
        // boards cover the week containing `now`, so last week's XP resetting
        // passes nobody.
        func board(_ completions: [TaskCompletion]) -> [WeeklyXPEntry] {
            WeeklyLeaderboard.entries(members: members, completions: completions, referenceDate: now)
        }
        let boardBefore = board(before.contributions)
        let boardNow = board(contributions)
        if let meBefore = boardBefore.first(where: { $0.id == currentUser.id }),
           let meNow = boardNow.first(where: { $0.id == currentUser.id }) {
            let rankBefore = WeeklyLeaderboard.rank(of: meBefore, among: boardBefore, metric: .xp)
            let rankNow = WeeklyLeaderboard.rank(of: meNow, among: boardNow, metric: .xp)
            let xpBefore = Dictionary(boardBefore.map { ($0.id, $0.weeklyXP) }, uniquingKeysWith: { first, _ in first })
            // They must have earned XP: undoing your own chore isn't a pass.
            // Someone not seen before only counts if you had XP to overtake;
            // otherwise joining a household would report everyone ahead of you.
            if rankNow > rankBefore, let passer = boardNow.first(where: { entry in
                guard let before = xpBefore[entry.id] else { return false }
                return before <= meBefore.weeklyXP
                    && entry.weeklyXP > max(before, meNow.weeklyXP)
                    && (known[entry.id] != nil || meBefore.weeklyXP > 0)
            }) {
                add(passer.profile, .passedYou(newRank: rankNow))
            }
        }
        return activities
    }
}
