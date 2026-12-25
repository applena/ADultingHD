import Foundation

// MARK: - User Profile

struct UserProfile: Codable, Identifiable {
    var id: UUID = UUID()
    var name: String = ""
    var avatar: String = "person.crop.circle.fill"
    var totalXP: Int = 0
    var coins: Int = 0
    var currentStreak: Int = 0
    var longestStreak: Int = 0
    var lastActiveDate: Date?
    var unlockedAchievements: [String] = []
    var totalTasksCompleted: Int = 0
    var joinDate: Date = Date()
    var avatarState: AvatarState = AvatarState()
    /// One time per day this user was active in households since removed from
    /// their devices. Their completions are erased; these keep the streak.
    /// Never sent to CloudKit.
    var retainedActiveDays: [Date] = []

    static let maxLevel = 4_472
    static let maxTotalXP = xpThreshold(for: maxLevel)
    static let maxCoins = 1_000_000_000
    static let maxStreak = 100_000
    static let maxTasksCompleted = 10_000_000

    private static func xpThreshold(for level: Int) -> Int {
        guard level > 0 else { return 0 }
        return level * (level + 1) / 2 * 100
    }

    private var clampedTotalXP: Int {
        totalXP.clamped(to: 0...Self.maxTotalXP)
    }

    var level: Int {
        // Each level requires progressively more XP: level N needs N*100 XP
        // Total XP for level L = sum(1..L) * 100 = L*(L+1)/2 * 100
        let xp = clampedTotalXP
        guard xp >= 100 else { return 0 }
        if xp >= Self.maxTotalXP { return Self.maxLevel }
        let k = xp / 100
        var lvl = min(Self.maxLevel - 1, max(0, Int((Double(1 + 8 * k).squareRoot() - 1.0) / 2.0)))
        while lvl < Self.maxLevel && Self.xpThreshold(for: lvl + 1) <= xp {
            lvl += 1
        }
        while lvl > 0 && Self.xpThreshold(for: lvl) > xp {
            lvl -= 1
        }
        return lvl
    }

    var xpForCurrentLevel: Int {
        Self.xpThreshold(for: level)
    }

    var xpForNextLevel: Int {
        let lvl = level
        return lvl >= Self.maxLevel ? Self.maxTotalXP : Self.xpThreshold(for: lvl + 1)
    }

    var xpProgress: Double {
        let lvl = level
        if lvl >= Self.maxLevel { return 1 }
        let currentLevelXP = Self.xpThreshold(for: lvl)
        let needed = Self.xpThreshold(for: lvl + 1) - currentLevelXP
        guard needed > 0 else { return 0 }
        let progress = Double(clampedTotalXP - currentLevelXP) / Double(needed)
        return min(max(progress, 0), 1)
    }

    func sanitized() -> UserProfile {
        var copy = self
        copy.totalXP = totalXP.clamped(to: 0...Self.maxTotalXP)
        copy.coins = coins.clamped(to: 0...Self.maxCoins)
        copy.currentStreak = currentStreak.clamped(to: 0...Self.maxStreak)
        copy.longestStreak = max(copy.currentStreak, longestStreak.clamped(to: 0...Self.maxStreak))
        copy.totalTasksCompleted = totalTasksCompleted.clamped(to: 0...Self.maxTasksCompleted)
        return copy
    }

    var levelTitle: String {
        switch level {
        case 0: "Rookie Roommate"
        case 1...3: "Tidy Trainee"
        case 4...7: "Chore Champion"
        case 8...12: "Domestic Dynamo"
        case 13...19: "Household Hero"
        case 20...29: "Adulting Apprentice"
        case 30...44: "Adulting Adept"
        case 45...64: "Adulting Expert"
        case 65...99: "Adulting Master"
        default: "Adulting Legend"
        }
    }

    /// Streak bonus XP awarded on top of a task's base XP when completing
    /// with `streak` consecutive active days — +2 XP per day, capped at 50.
    /// Shared by `DataStore.completeTask` (the award) and the streak-at-risk
    /// notification copy (the incentive), so they can't drift apart.
    static func streakBonusXP(for streak: Int) -> Int {
        streak > 0 ? min(streak, 25) * 2 : 0
    }

    /// Best-effort name for a fresh profile. macOS exposes the logged-in
    /// user's full name; iOS does not surface the iCloud name to third-party
    /// apps, so we return an empty string and rely on the onboarding prompt
    /// or Settings field to fill it in.
    static func defaultPlayerName() -> String {
        #if os(macOS)
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return full.isEmpty ? "" : full
        #else
        return ""
        #endif
    }
}

// MARK: - Tolerant decoding
//
// Synthesized decoding fails on any missing key, and a profile that fails to
// decode takes households.json with it. Only identity fields are required;
// everything else falls back to its default. See "Changing persisted models"
// in CLAUDE.md.

extension UserProfile {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = UserProfile()
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar) ?? defaults.avatar
        totalXP = try c.decodeIfPresent(Int.self, forKey: .totalXP) ?? 0
        coins = try c.decodeIfPresent(Int.self, forKey: .coins) ?? 0
        currentStreak = try c.decodeIfPresent(Int.self, forKey: .currentStreak) ?? 0
        longestStreak = try c.decodeIfPresent(Int.self, forKey: .longestStreak) ?? 0
        lastActiveDate = try c.decodeIfPresent(Date.self, forKey: .lastActiveDate)
        unlockedAchievements = try c.decodeIfPresent([String].self, forKey: .unlockedAchievements) ?? []
        totalTasksCompleted = try c.decodeIfPresent(Int.self, forKey: .totalTasksCompleted) ?? 0
        joinDate = try c.decodeIfPresent(Date.self, forKey: .joinDate) ?? defaults.joinDate
        avatarState = try c.decodeIfPresent(AvatarState.self, forKey: .avatarState) ?? defaults.avatarState
        retainedActiveDays = try c.decodeIfPresent([Date].self, forKey: .retainedActiveDays) ?? []
    }
}

// MARK: - Bounded Arithmetic

extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }

    func saturatingAdding(_ other: Int) -> Int {
        let (sum, overflow) = addingReportingOverflow(other)
        if !overflow { return sum }
        return other >= 0 ? Int.max : Int.min
    }
}
