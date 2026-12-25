import Foundation

// MARK: - Household Activity Feed

enum HouseholdActivityEvent {
    case joinedHousehold
    case completedTask(name: String, xp: Int)
    case leveledUp(level: Int)
    case achievementUnlocked(name: String)
    case achievementsUnlocked(count: Int)
    case passedYou(newRank: Int)
}

struct HouseholdActivity: Identifiable {
    let id = UUID()
    let profileId: UUID
    let profileName: String
    let avatarState: AvatarState
    let event: HouseholdActivityEvent
    let timestamp: Date

    var displayTitle: String {
        switch event {
        case .joinedHousehold:
            return "\(profileName) joined the household"
        case .completedTask(let name, let xp):
            return "\(profileName) completed '\(name)' +\(xp) XP"
        case .leveledUp(let level):
            return "\(profileName) reached Level \(level)!"
        case .achievementUnlocked(let name):
            return "\(profileName) unlocked \(name)"
        case .achievementsUnlocked(let count):
            return "\(profileName) unlocked \(count) achievements"
        case .passedYou(let rank):
            return "\(profileName) passed you (you're now #\(rank))"
        }
    }

    var notificationTitle: String {
        switch event {
        case .joinedHousehold: return "\(profileName) joined your household!"
        case .completedTask: return "\(profileName) is adulting!"
        case .leveledUp: return "\(profileName) leveled up!"
        case .achievementUnlocked: return "\(profileName) unlocked an achievement!"
        case .achievementsUnlocked(let count): return "\(profileName) unlocked \(count) achievements!"
        case .passedYou: return "\(profileName) passed you!"
        }
    }

    var notificationBody: String {
        switch event {
        case .joinedHousehold: return "You can now share chores together."
        case .completedTask(let name, let xp): return "Completed '\(name)' for +\(xp) XP"
        case .leveledUp(let level): return "Now Level \(level) on the household leaderboard"
        case .achievementUnlocked(let name): return name
        case .achievementsUnlocked(let count): return "Unlocked \(count) new achievements"
        case .passedYou(let newRank): return "You dropped to #\(newRank) on the leaderboard. Time to catch up!"
        }
    }
}
