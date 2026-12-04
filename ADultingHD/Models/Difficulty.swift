import Foundation

// MARK: - Difficulty

enum Difficulty: Int, Codable, CaseIterable, Identifiable, Comparable {
    case easy = 1
    case medium = 2
    case hard = 3
    case epic = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .easy: "Easy"
        case .medium: "Medium"
        case .hard: "Hard"
        case .epic: "Epic"
        }
    }

    var icon: String {
        switch self {
        case .easy: "tortoise"
        case .medium: "hare"
        case .hard: "flame"
        case .epic: "bolt.fill"
        }
    }

    static func < (lhs: Difficulty, rhs: Difficulty) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
