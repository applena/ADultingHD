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
/// Reading, unarchiving, archiving and writing cover the whole zone, so they
/// run on this actor rather than the main one. None of its methods suspends:
/// a removal runs wholly before or after a read or a save, never during one.
actor CloudKitZoneCache {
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
    private var zones: [String: Zone] = [:]
    private var removals: [String: Int] = [:]

    init(directory: URL?) {
        self.directory = directory
    }

    /// The default on-device location: Application Support, never iCloud.
    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ADultingHD/CloudKitZones", isDirectory: true)
    }

    func zone(_ key: String) -> Zone {
        var zone = zones[key] ?? load(key) ?? Zone()
        zone.generation = removals[key, default: 0]
        zones[key] = zone
        return zone
    }

    func store(_ zone: Zone, for key: String) {
        guard zone.generation == removals[key, default: 0] else { return }
        var zone = zone
        guard let directory, let token = zone.token else { zones[key] = zone; return }
        do {
            for (name, record) in zone.records where zone.archived[name] == nil {
                zone.archived[name] = try NSKeyedArchiver.archivedData(withRootObject: record, requiringSecureCoding: true)
            }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let plist = try encoder.encode(Stored(token: token, records: Array(zone.archived.values)))
            let compressed = try (plist as NSData).compressed(using: .lzfse) as Data
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try compressed.write(to: fileURL(key, in: directory), options: .atomic)
        } catch {
            // The in-memory copy still serves this launch; the next launch
            // fetches the zone in full.
            logger.error("☁️ Could not save zone cache: \(error.localizedDescription)")
        }
        zones[key] = zone
    }

    func remove(_ key: String) {
        zones.removeValue(forKey: key)
        removals[key, default: 0] += 1
        guard let directory else { return }
        try? FileManager.default.removeItem(at: fileURL(key, in: directory))
    }

    /// Drops every cached zone not in `keys`.
    func removeAll(except keys: Set<String>) {
        for key in Set(zones.keys).subtracting(keys) { remove(key) }
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let kept = Set(keys.map { fileURL($0, in: directory).lastPathComponent })
        for file in files where !kept.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func removeAll() {
        for key in Set(zones.keys).union(removals.keys) {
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

    private func load(_ key: String) -> Zone? {
        guard let directory,
              let data = try? Data(contentsOf: fileURL(key, in: directory)),
              let stored = Self.decodeStored(data) else { return nil }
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

    /// Files are LZFSE-compressed; earlier builds wrote the bare property
    /// list, which still loads. Bytes that decompress but don't decode are nil.
    private static func decodeStored(_ data: Data) -> Stored? {
        if let plist = try? (data as NSData).decompressed(using: .lzfse) as Data {
            return try? PropertyListDecoder().decode(Stored.self, from: plist)
        }
        return try? PropertyListDecoder().decode(Stored.self, from: data)
    }

    private func fileURL(_ key: String, in directory: URL) -> URL {
        let name = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        return directory.appendingPathComponent("\(name).plist")
    }
}
