import CloudKit
import Foundation
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "CloudKitZoneCache")

/// One page of a zone-change fetch.
struct CloudKitZoneChanges {
    var changed: [CKRecord]
    var deleted: [CKRecord.ID]
    /// Where the next fetch continues, archived.
    var token: Data
    var moreComing: Bool
}

/// What this device last fetched of each household zone, with the change
/// token to fetch from next. Pulls fetch only what changed since that token
/// and apply it here, so a pull with no remote changes transfers no records,
/// and the cache always holds the whole zone: a record missing from it was
/// deleted. Only the app's own record types and the share (for its
/// participants) are kept, not the root record. Losing the cache only costs
/// one full fetch.
///
/// The bookkeeping stays on the main actor. Reading, unarchiving, archiving,
/// encoding and writing run off it, since they cover the whole zone.
@MainActor
final class CloudKitZoneCache {
    struct Zone: Sendable {
        var token: Data?
        fileprivate(set) var records: [String: CKRecord] = [:]
        /// Each record's archived bytes; missing for records changed since
        /// the last save, so a save archives only those.
        fileprivate var archived: [String: Data] = [:]
        /// `remove` calls seen when this copy was read; a save after a newer
        /// removal is dropped so it can't bring a deleted zone back.
        fileprivate var generation = 0

        /// Empties the copy for a full fetch, keeping its generation.
        mutating func reset() {
            self = Zone(generation: generation)
        }

        mutating func apply(_ page: CloudKitZoneChanges) {
            for record in page.changed where CloudKitZoneCache.cachedTypes.contains(record.recordType) {
                records[record.recordID.recordName] = record
                archived.removeValue(forKey: record.recordID.recordName)
            }
            for id in page.deleted {
                records.removeValue(forKey: id.recordName)
                archived.removeValue(forKey: id.recordName)
            }
            token = page.token
        }
    }

    private struct Stored: Codable {
        var token: Data
        var records: [Data]
    }

    nonisolated static let cachedTypes: Set<String> = [
        RecordType.task, RecordType.completion,
        RecordType.profile, RecordType.supplyStock, CKRecord.SystemType.share,
    ]

    /// Nil keeps the cache in memory only (tests).
    private let directory: URL?
    /// Tests only: awaited after each disk read and write, before its result
    /// takes effect, and told whether that work was on the main thread.
    private let diskWorkHook: (@Sendable (_ onMainThread: Bool) async -> Void)?
    private var zones: [String: Zone] = [:]
    /// How many times each zone was removed. Every key asked for has an
    /// entry, so `removeAll` also reaches a copy that is still being read.
    private var removals: [String: Int] = [:]
    /// How many saves of each zone started, so only the latest reaches disk.
    private var saves: [String: Int] = [:]

    init(directory: URL?, diskWorkHook: (@Sendable (_ onMainThread: Bool) async -> Void)? = nil) {
        self.directory = directory
        self.diskWorkHook = diskWorkHook
    }

    /// The default on-device location: Application Support, never iCloud.
    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ADultingHD/CloudKitZones", isDirectory: true)
    }

    func zone(_ key: String) async -> Zone {
        let generation = removals[key, default: 0]
        removals[key] = generation
        var found = zones[key]
        if found == nil, let directory {
            let loaded = await Self.read(fileURL(key, in: directory), hook: diskWorkHook)
            // Removed meanwhile: an empty copy from before the removal, so
            // its save is dropped.
            guard removals[key] == generation else { return Zone(generation: generation) }
            // A newer copy may have been stored meanwhile.
            found = zones[key] ?? loaded
        }
        var zone = found ?? Zone()
        zone.generation = generation
        zones[key] = zone
        return zone
    }

    /// Keeps `zone` in memory at once, and returns once it is also on disk,
    /// unless a removal or a newer save overtook it.
    ///
    /// The file is staged beside its destination off the main actor, then
    /// renamed into place on it, where no removal can come between the check
    /// and the rename. A removed zone never reaches the path a load reads.
    func store(_ zone: Zone, for key: String) async {
        guard isCurrent(zone, for: key) else { return }
        zones[key] = zone
        guard let directory, let token = zone.token else { return }
        let url = fileURL(key, in: directory)
        let staged = url.appendingPathExtension(UUID().uuidString)
        saves[key, default: 0] += 1
        let save = saves[key]
        let archived = await Self.write(zone, token: token, to: staged, hook: diskWorkHook)
        guard let archived, isCurrent(zone, for: key), saves[key] == save else {
            try? FileManager.default.removeItem(at: staged)
            return
        }
        guard rename(staged.path, url.path) == 0 else {
            logger.error("☁️ Could not save zone cache: error \(errno)")
            try? FileManager.default.removeItem(at: staged)
            return
        }
        // Keep the new bytes of records that haven't changed since.
        for (name, data) in archived where zones[key]?.records[name] === zone.records[name] {
            zones[key]?.archived[name] = data
        }
    }

    func remove(_ key: String) {
        zones.removeValue(forKey: key)
        removals[key, default: 0] += 1
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        // The zone's file, and any save of it still staged beside it.
        let name = fileURL(key, in: directory).lastPathComponent
        for file in files where file.lastPathComponent.hasPrefix(name) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Drops every cached zone not in `keys`.
    func removeAll(except keys: Set<String>) {
        for key in Set(removals.keys).subtracting(keys) { remove(key) }
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let kept = Set(keys.map { fileURL($0, in: directory).lastPathComponent })
        for file in files where !kept.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func removeAll() {
        for key in removals.keys {
            removals[key, default: 0] += 1
        }
        zones.removeAll()
        guard let directory,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: nil
              ) else { return }
        for entry in entries {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// Whether `zone` was read after the last removal of `key`.
    private func isCurrent(_ zone: Zone, for key: String) -> Bool {
        zone.generation == removals[key, default: 0]
    }

    @concurrent
    private nonisolated static func read(
        _ url: URL, hook: (@Sendable (Bool) async -> Void)?
    ) async -> Zone? {
        let zone = load(url)
        await hook?(pthread_main_np() != 0)
        return zone
    }

    private nonisolated static func load(_ url: URL) -> Zone? {
        guard let data = try? Data(contentsOf: url),
              let stored = try? PropertyListDecoder().decode(Stored.self, from: data) else { return nil }
        var zone = Zone(token: stored.token)
        for archived in stored.records {
            // One unreadable record makes the cache untrustworthy as a
            // picture of the whole zone: start over with a full fetch.
            guard let record = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [CKRecord.self, CKShare.self], from: archived) as? CKRecord else {
                return nil
            }
            zone.records[record.recordID.recordName] = record
            zone.archived[record.recordID.recordName] = archived
        }
        return zone
    }

    /// Archives the records changed since the last save and writes the zone.
    /// Returns those records' bytes, so the next save can reuse them, or nil
    /// when the file wasn't written.
    @concurrent
    private nonisolated static func write(
        _ zone: Zone, token: Data, to url: URL, hook: (@Sendable (Bool) async -> Void)?
    ) async -> [String: Data]? {
        do {
            var archived: [String: Data] = [:]
            for (name, record) in zone.records where zone.archived[name] == nil {
                archived[name] = try NSKeyedArchiver.archivedData(withRootObject: record, requiringSecureCoding: true)
            }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(Stored(token: token, records: Array(zone.archived.values) + archived.values))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            await hook?(pthread_main_np() != 0)
            return archived
        } catch {
            // The in-memory copy still serves this launch; the next launch
            // fetches what the file on disk lacks.
            logger.error("☁️ Could not save zone cache: \(error.localizedDescription)")
            return nil
        }
    }

    private func fileURL(_ key: String, in directory: URL) -> URL {
        let name = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        return directory.appendingPathComponent("\(name).plist")
    }
}
