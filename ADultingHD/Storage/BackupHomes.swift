import CryptoKit
import Foundation

extension TaskStore {
    /// An owned home in a backup, other than the one open at export.
    struct HouseholdBackup: Codable {
        var id: UUID
        let name: String
        let tasks: [HouseholdTask]
        let supplyStock: [String: SupplyStock]

        func sanitized() -> HouseholdBackup {
            HouseholdBackup(id: id, name: name, tasks: tasks.map { $0.sanitized() }, supplyStock: supplyStock)
        }
    }
}

/// Where a backup's other homes go on this device.
struct BackupHomePlan {
    /// Homes to create, each under the id it gets here.
    private(set) var added: [TaskStore.HouseholdBackup] = []
    /// Backup home id to its id on this device, where they differ.
    private(set) var completionHomeIDs: [UUID: UUID] = [:]

    init() {}

    /// A home still listed under its backup id is left alone. Any other gets a
    /// new id derived from the old one, so importing the same file again finds
    /// that home instead of adding a second. A new id the user has since
    /// removed is passed over for the next one, because every device erases a
    /// removed home. So is one that belongs to another home in the file,
    /// including `open`, the home open at export.
    init(_ homes: [TaskStore.HouseholdBackup], open: UUID?, listed: Set<UUID>, removed: Set<UUID>) {
        var claimed = Set(homes.map(\.id) + [open].compactMap { $0 })
        for home in homes where !listed.contains(home.id) {
            var attempt = 1
            var id = Self.restoredID(for: home.id)
            while claimed.contains(id) || removed.contains(id) && !listed.contains(id) {
                attempt += 1
                id = Self.restoredID(for: home.id, attempt: attempt)
            }
            claimed.insert(id)
            completionHomeIDs[home.id] = id
            guard !listed.contains(id) else { continue }
            var restored = home
            restored.id = id
            added.append(restored)
        }
    }

    /// Every id comes from the backup's own, never from an earlier result, so
    /// a listed one can only be this home's: two homes never share one.
    static func restoredID(for id: UUID, attempt: Int = 1) -> UUID {
        let digest = Array(SHA256.hash(data: Data("restored-home:\(id.uuidString):\(attempt)".utf8)))
        return NSUUID(uuidBytes: digest) as UUID
    }
}
