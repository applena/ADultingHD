import Foundation

// Legacy room/schedule compatibility for `HouseholdTask`.
//
// Before #54 every task had a required `category` (a fixed `TaskCategory`)
// and a required `frequency`. Rooms are now an optional freeform string, but
// two kinds of compatibility code must stay:
//
// - Decoding: `HouseholdTask.init(from:)`, `HouseholdTask(from: CKRecord)` and
//   the `task_planning.json` sidecar in `TaskStore` read the old `category` /
//   `frequency` keys so existing users' files and CloudKit records still load.
//   Never remove these.
// - Dual writes: tasks are still written with `category` and a non-empty
//   `frequency` (and CloudKit records with `planningSchemaVersion` plus the
//   legacy fields) so builds from before #54 can read new data. Remove them
//   only once every TestFlight/App Store build older than the first build
//   containing #54 has expired or been superseded (TestFlight builds expire
//   after 90 days; check App Store Connect for the oldest active build).
//   Tracked in #124.
//
// Nothing else should read `category`: views take a room's icon and color
// from `Theme.roomIcon` / `Theme.roomColor`.

extension HouseholdTask {
    /// The legacy category this task's room projects to, for the dual-written
    /// `category` field. A custom or missing room projects to `General`.
    var category: TaskCategory { TaskCategory.legacyFallback(for: room) }
}

// MARK: - Task Category

enum TaskCategory: String, Codable, CaseIterable, Identifiable {
    case kitchen = "Kitchen"
    case bathroom = "Bathroom"
    case bedroom = "Bedroom"
    case livingRoom = "Living Room"
    case laundry = "Laundry"
    case outdoor = "Outdoor"
    case garage = "Garage"
    case office = "Office"
    case general = "General"

    var id: String { rawValue }

    /// Maps the fixed legacy category vocabulary onto the new freeform room
    /// field. `General` represented "no meaningful room" in older records,
    /// so it migrates to `nil` instead of becoming a user-visible room.
    var roomValue: String? { self == .general ? nil : rawValue }

    static func legacyFallback(for room: String?) -> TaskCategory {
        guard let room = HouseholdTask.normalizedRoom(room) else { return .general }
        let identity = HouseholdTask.roomIdentity(room)
        return allCases.first { HouseholdTask.roomIdentity($0.rawValue) == identity } ?? .general
    }

    var icon: String {
        switch self {
        case .kitchen: "fork.knife"
        case .bathroom: "shower"
        case .bedroom: "bed.double"
        case .livingRoom: "sofa"
        case .laundry: "washer"
        case .outdoor: "leaf"
        case .garage: "car"
        case .office: "desktopcomputer"
        case .general: "house"
        }
    }
}
