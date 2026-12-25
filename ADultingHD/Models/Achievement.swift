import Foundation

// MARK: - Achievement

struct Achievement: Identifiable, Hashable {
    let id: String
    let name: String
    let description: String
    let icon: String
    let requirement: String
    let flavorText: String
    let targetValue: Int

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: Achievement, rhs: Achievement) -> Bool {
        lhs.id == rhs.id
    }

    /// The achievements this player is shown and can count: Pro sees all.
    static func visible(unlocksAll: Bool) -> [Achievement] {
        unlocksAll ? allAchievements : allAchievements.filter { StoreManager.freeAchievementIDs.contains($0.id) }
    }

    /// How many of `achievements` are unlocked. Stored ids outside that
    /// list don't count.
    static func unlockedCount(of achievements: [Achievement], in profile: UserProfile) -> Int {
        achievements.filter { profile.unlockedAchievements.contains($0.id) }.count
    }

    func currentProgress(profile: UserProfile, completions: [TaskCompletion], calendar: Calendar = .current) -> Int {
        switch id {
        case "first_task", "ten_tasks", "fifty_tasks", "hundred_tasks":
            return profile.totalTasksCompleted
        case "streak_3", "streak_7", "streak_14", "streak_30", "streak_100":
            return max(profile.currentStreak, profile.longestStreak)
        case "level_5", "level_10", "level_25":
            return profile.level
        case "xp_1000", "xp_10000":
            return profile.totalXP
        case "five_in_day":
            let grouped = Dictionary(grouping: completions) { calendar.startOfDay(for: $0.completedAt) }
            return grouped.values.map(\.count).max() ?? 0
        case "early_bird", "room_sweep":
            return profile.unlockedAchievements.contains(id) ? 1 : 0
        default:
            return 0
        }
    }

    var progressFraction: (UserProfile, [TaskCompletion]) -> Double {
        { profile, completions in
            let current = self.currentProgress(profile: profile, completions: completions)
            guard targetValue > 0 else { return 0 }
            return min(1.0, Double(current) / Double(targetValue))
        }
    }
}

let allAchievements: [Achievement] = [
    Achievement(id: "first_task", name: "First Steps", description: "Complete your first task", icon: "star", requirement: "Complete 1 task", flavorText: "Every journey begins with a single sweep.", targetValue: 1),
    Achievement(id: "ten_tasks", name: "Getting Started", description: "Complete 10 tasks", icon: "star.fill", requirement: "Complete 10 tasks", flavorText: "You're building momentum. The house can feel it.", targetValue: 10),
    Achievement(id: "fifty_tasks", name: "Half Century", description: "Complete 50 tasks", icon: "trophy", requirement: "Complete 50 tasks", flavorText: "Fifty down. Your home thanks you.", targetValue: 50),
    Achievement(id: "hundred_tasks", name: "Centurion", description: "Complete 100 tasks", icon: "trophy.fill", requirement: "Complete 100 tasks", flavorText: "A hundred acts of adulting. Legendary.", targetValue: 100),
    Achievement(id: "streak_3", name: "Three-peat", description: "Maintain a 3-day streak", icon: "flame", requirement: "3-day streak", flavorText: "Three days in a row — you're on fire!", targetValue: 3),
    Achievement(id: "streak_7", name: "Week Warrior", description: "Maintain a 7-day streak", icon: "flame.fill", requirement: "7-day streak", flavorText: "A full week of consistency. That's real discipline.", targetValue: 7),
    Achievement(id: "streak_14", name: "Fortnight Force", description: "Maintain a 14-day streak", icon: "bolt", requirement: "14-day streak", flavorText: "Two weeks strong. You're unstoppable.", targetValue: 14),
    Achievement(id: "streak_30", name: "Monthly Master", description: "Maintain a 30-day streak", icon: "bolt.fill", requirement: "30-day streak", flavorText: "A whole month! Adulting is now a habit.", targetValue: 30),
    Achievement(id: "streak_100", name: "Unstoppable", description: "Maintain a 100-day streak", icon: "bolt.circle.fill", requirement: "100-day streak", flavorText: "100 days. You've transcended mere adulting.", targetValue: 100),
    Achievement(id: "level_5", name: "Leveling Up", description: "Reach level 5", icon: "arrow.up.circle", requirement: "Reach level 5", flavorText: "Level 5! You've graduated from 'figuring it out.'", targetValue: 5),
    Achievement(id: "level_10", name: "Double Digits", description: "Reach level 10", icon: "arrow.up.circle.fill", requirement: "Reach level 10", flavorText: "Double digits. The neighbors are impressed.", targetValue: 10),
    Achievement(id: "level_25", name: "Quarter Century", description: "Reach level 25", icon: "crown", requirement: "Reach level 25", flavorText: "Level 25. You practically run this house.", targetValue: 25),
    Achievement(id: "room_sweep", name: "Room Sweep", description: "Finish every due task in one room in a day", icon: "sparkles", requirement: "Clear a room's due tasks (at least two) in a day", flavorText: "One room, spotless. The rest of the house is jealous.", targetValue: 1),
    Achievement(id: "early_bird", name: "Early Bird", description: "Complete a task before it's due", icon: "sunrise", requirement: "Complete a task early", flavorText: "Ahead of schedule? Who even are you?", targetValue: 1),
    Achievement(id: "five_in_day", name: "Productive Day", description: "Complete 5 tasks in one day", icon: "sparkles", requirement: "5 tasks in one day", flavorText: "Five in a day! That's a power session.", targetValue: 5),
    Achievement(id: "xp_1000", name: "XP Collector", description: "Earn 1,000 total XP", icon: "bitcoinsign.circle", requirement: "1,000 total XP", flavorText: "A thousand points of clean.", targetValue: 1000),
    Achievement(id: "xp_10000", name: "XP Hoarder", description: "Earn 10,000 total XP", icon: "bitcoinsign.circle.fill", requirement: "10,000 total XP", flavorText: "Ten thousand XP. You're basically a chore wizard.", targetValue: 10000),
]
