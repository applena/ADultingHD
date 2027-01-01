import Foundation
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "TaskStore")

enum BackupImportError: LocalizedError {
    case invalidFile, staleHousehold, downloadingHistory, awaitingHouseholds, saveFailed

    var errorDescription: String? {
        switch self {
        case .invalidFile: "That backup is invalid or unsupported. Nothing was changed."
        case .staleHousehold: "The household changed. Nothing was imported. Select the intended household and try again."
        case .downloadingHistory: "iCloud is downloading completion history. Nothing was imported. Try again when it finishes."
        case .awaitingHouseholds: "iCloud is still checking for your households. Nothing was imported. Try again when they finish loading."
        case .saveFailed: "Couldn’t save the entire backup on this device. Some data may have changed. Check available storage and try again."
        }
    }
}

actor TaskStore {
    /// Sidecar fields that an older app build cannot decode or rewrite. The
    /// snapshots distinguish an old client's deliberate legacy-field edit
    /// from a routine whole-file rewrite that merely dropped additive keys.
    struct TaskPlanningMetadata: Codable, Equatable {
        let id: UUID
        let room: String?
        let scheduleFrequency: TaskFrequency
        let legacyCategorySnapshot: String
        let legacyFrequencySnapshot: String
    }

    struct StoredTaskPlanningFields: Decodable {
        let id: UUID
        let hasRoom: Bool
        let hasScheduleFrequency: Bool
        let category: String?
        let frequency: String?

        private enum CodingKeys: String, CodingKey {
            case id, room, scheduleFrequency, category, frequency
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            hasRoom = container.contains(.room)
            hasScheduleFrequency = container.contains(.scheduleFrequency)
            category = try container.decodeIfPresent(String.self, forKey: .category)
            frequency = try container.decodeIfPresent(String.self, forKey: .frequency)
        }
    }

    private let fileManager = FileManager.default
    private let directory: URL
    private let cloudDirectory: URL?
    private let usesSystemICloud: Bool
    private let cloudProbe: CloudPathProbe?
    private var unreadableFiles: Set<URL> = []
    /// Each file's modification date when this device last read or wrote it.
    /// A different date in iCloud means another device has written since.
    private var knownDates: [URL: Date] = [:]
    /// Files whose last read failed without returning any bytes, unlike a
    /// damaged file, which was read.
    private var failedReads: Set<URL> = []
    /// Paths whose iCloud copy the last load couldn't read. One that arrives
    /// since then still hasn't been loaded.
    private var unreadPaths: Set<String> = []
    /// iCloud files the last load looked for and didn't find.
    private var absentPaths: Set<String> = []
    /// What iCloud's copy held when this device last loaded or wrote it, if
    /// that is also what the app has in memory.
    private var syncedData: [String: Data] = [:]

    /// Holds the folders of stores that unit tests create without one. Its
    /// first use in a test process deletes what the previous run left.
    private static let testRoot: URL = {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ADultingHDTests", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        return root
    }()

    /// Unit tests, including DataStore's internal TaskStore, must never reach
    /// application Documents or iCloud. Explicit roots also make recovery tests
    /// independent of the host's account and filesystem state.
    init(directory: URL? = nil, cloudDirectory: URL? = nil, cloudProbe: CloudPathProbe? = nil) {
        let isTesting = ProcessInfo.processInfo.isRunningUnitTests
        if let directory {
            self.directory = directory
        } else if isTesting {
            self.directory = Self.testRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        } else {
            self.directory = (FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("ADultingHD", isDirectory: true)
        }
        self.cloudDirectory = cloudDirectory
        usesSystemICloud = directory == nil && cloudDirectory == nil && !isTesting
        self.cloudProbe = cloudProbe ?? (usesSystemICloud ? CloudPathProbe {
            Task { @MainActor in NotificationCenter.default.post(name: .dataDidSync, object: nil) }
        } : nil)
    }

    private var documentsURL: URL { directory }

    /// The container lookup can itself be slow, so a found root is kept;
    /// a missing one is asked again in case iCloud signs in later.
    private var systemICloudURL: URL?

    /// The iCloud root whenever iCloud is set up, even while iCloud Drive is
    /// not answering. Decides whether a fresh install must wait to reconcile.
    private var configuredICloudURL: URL? {
        if let cloudDirectory { return cloudDirectory }
        guard usesSystemICloud else { return nil }
        if systemICloudURL == nil {
            systemICloudURL = fileManager.url(forUbiquityContainerIdentifier: CloudConfig.containerID)?
                .appendingPathComponent("Documents/ADultingHD", isDirectory: true)
        }
        return systemICloudURL
    }

    /// The iCloud root, or nil while iCloud Drive is not answering.
    private var iCloudURL: URL? {
        guard let root = configuredICloudURL, answering(root.appendingPathComponent(Self.indexFilename)) else { return nil }
        return root
    }

    /// iCloud is set up but not answering, so its copies can't be erased now.
    var isICloudStalled: Bool { configuredICloudURL != nil && iCloudURL == nil }

    /// False while `url`'s iCloud folder is stalled (see `CloudPathProbe`).
    private func answering(_ url: URL) -> Bool {
        cloudProbe?.isReady(url) ?? true
    }

    private var tasksURL: URL { documentsURL.appendingPathComponent("tasks.json") }
    private var completionsURL: URL { documentsURL.appendingPathComponent("completions.json") }
    private var supplyStockURL: URL { documentsURL.appendingPathComponent("supply_stock.json") }
    private var householdURL: URL { documentsURL.appendingPathComponent("household.json") }
    /// Device-only choices (never mirrored to iCloud), such as which
    /// household this device has open.
    private var deviceStateURL: URL { documentsURL.appendingPathComponent("device_state.json") }

    /// `<root>/households/<id>/`, under Documents or the iCloud container.
    private static func householdDir(_ householdId: UUID, in root: URL) -> URL {
        root.appendingPathComponent("households", isDirectory: true)
            .appendingPathComponent(householdId.uuidString, isDirectory: true)
    }

    /// A file kept on this device and mirrored to iCloud.
    private struct SyncedFile {
        let local: URL
        /// Nil while iCloud is off or not answering.
        let cloud: URL?
        /// Its place in the app's iCloud folder.
        let path: String
    }

    private func globalFile(_ name: String) -> SyncedFile {
        SyncedFile(local: documentsURL.appendingPathComponent(name), cloud: cloudURL(for: name), path: name)
    }

    private func householdFile(_ name: String, householdId: UUID, mirror: TaskMirror) -> SyncedFile {
        let cloudName = Self.cloudFilename(name, mirror: mirror)
        return SyncedFile(local: scopedLocal(name, householdId: householdId),
                          cloud: scopedCloud(cloudName, householdId: householdId),
                          path: "households/\(householdId.uuidString)/\(cloudName)")
    }

    private func scopedLocal(_ filename: String, householdId: UUID) -> URL {
        Self.householdDir(householdId, in: documentsURL).appendingPathComponent(filename)
    }

    private func scopedCloud(_ filename: String, householdId: UUID) -> URL? {
        guard let root = iCloudURL else { return nil }
        let url = Self.householdDir(householdId, in: root).appendingPathComponent(filename)
        return answering(url) ? url : nil
    }

    /// A newer iCloud placeholder or corrupt JSON file must not hide a usable
    /// local copy. Reads do not rewrite either candidate during recovery.
    private func loadValid<Value: Decodable>(
        _ type: Value.Type,
        local: URL,
        cloud: URL?,
        validate: (Value) -> Bool = { _ in true }
    ) -> (value: Value, data: Data, recovered: Bool, url: URL)? {
        let candidates = ([local] + (cloud.map { [$0] } ?? []))
            .filter { fileManager.fileExists(atPath: $0.path) }
            .map { (url: $0, date: modificationDate(of: $0)) }
            .sorted { $0.date > $1.date }
        // Dated before the reads, so a copy arriving during one still counts
        // as new. The copies passed over count as read too.
        for candidate in candidates { knownDates[candidate.url] = candidate.date }
        failedReads.subtract([local] + (cloud.map { [$0] } ?? []))
        var recovered = false
        for (url, _) in candidates {
            do {
                failedReads.insert(url)
                let data = try Data(contentsOf: url)
                failedReads.remove(url)
                let value = try decoder.decode(type, from: data)
                guard validate(value) else { throw StorageError.invalidData }
                unreadableFiles.remove(url)
                return (value, data, recovered, url)
            } catch {
                recovered = true
                unreadableFiles.insert(url)
                logger.error("Could not load \(url.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            }
        }
        return nil
    }

    /// One copy, whichever it is.
    private func read<Value: Decodable>(
        _ type: Value.Type, at url: URL, validate: (Value) -> Bool = { _ in true }
    ) -> (value: Value, data: Data, recovered: Bool, url: URL)? {
        loadValid(type, local: url, cloud: nil, validate: validate)
    }

    /// `loadValid`, skipping an iCloud copy that hasn't downloaded rather than
    /// waiting for it. Remembers whether iCloud's copy was read.
    private func loadSynced<Value: Decodable>(
        _ type: Value.Type, _ file: SyncedFile, validate: (Value) -> Bool = { _ in true }
    ) -> (value: Value, data: Data, recovered: Bool, url: URL)? {
        let cloud = file.cloud.flatMap { isUndownloaded($0) ? nil : $0 }
        let loaded = loadValid(type, local: file.local, cloud: cloud, validate: validate)
        if cloud.map(failedReads.contains) ?? isICloudConfigured {
            unreadPaths.insert(file.path)
        } else {
            unreadPaths.remove(file.path)
        }
        if let cloud, !fileManager.fileExists(atPath: cloud.path) {
            absentPaths.insert(file.path)
            knownDates[cloud] = nil
        } else {
            absentPaths.remove(file.path)
        }
        if let loaded, loaded.url == cloud {
            syncedData[file.path] = loaded.data
        } else if loaded?.data != syncedData[file.path] {
            syncedData[file.path] = nil
        }
        return loaded
    }

    private func modificationDate(of url: URL) -> Date {
        // A URL caches what it read, which a write since has made stale.
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private enum StorageError: LocalizedError {
        case invalidData
        case verificationFailed
        case iCloudUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidData: "Saved data contains invalid or duplicate identifiers."
            case .verificationFailed: "The household could not be saved. Please try again."
            case .iCloudUnavailable: "iCloud Drive isn’t responding."
            }
        }
    }

    private func cloudURL(for filename: String) -> URL? {
        iCloudURL?.appendingPathComponent(filename)
    }

    /// Preserve unreadable bytes before a later explicit save replaces them.
    /// If preservation fails, fail the write instead of destroying recovery data.
    /// Returns false when the file already held exactly these bytes, so an
    /// unchanged save costs one read instead of a write, a read-back, and an
    /// iCloud upload.
    @discardableResult
    private func writeLocal(_ data: Data, to url: URL) throws -> Bool {
        if !unreadableFiles.contains(url), holds(data, at: url) { return false }
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if unreadableFiles.contains(url), fileManager.fileExists(atPath: url.path) {
            let recoveryURL = url.appendingPathExtension("recovery-\(UUID().uuidString)")
            try fileManager.copyItem(at: url, to: recoveryURL)
            unreadableFiles.remove(url)
        }
        try data.write(to: url, options: .atomic)
        guard holds(data, at: url) else { throw StorageError.verificationFailed }
        return true
    }

    /// Whether `url` holds exactly `data`, which then counts as known. Dated
    /// before the read, like a load.
    private func holds(_ data: Data, at url: URL) -> Bool {
        let date = modificationDate(of: url)
        guard (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) == data.count,
              (try? Data(contentsOf: url)) == data else { return false }
        knownDates[url] = date
        return true
    }

    private func writeCloud(_ data: Data, to file: SyncedFile) throws {
        guard let cloud = file.cloud else { throw StorageError.iCloudUnavailable }
        if try writeLocal(data, to: cloud), usesSystemICloud {
            Task { @MainActor in ICloudMonitor.shared.markLocalWrite() }
        }
        syncedData[file.path] = data
    }

    private func mirrorToCloud(_ data: Data, _ file: SyncedFile) {
        guard file.cloud != nil else { return }
        do {
            try writeCloud(data, to: file)
        } catch {
            logger.error("Could not mirror \(file.path, privacy: .public) to iCloud: \(error.localizedDescription)")
        }
    }

    /// Mirrors after a local write. A save that changed nothing locally
    /// leaves a newer iCloud copy alone: another device wrote it and this
    /// one hasn't loaded it yet, so mirroring would replace that device's
    /// changes with stale ones.
    private func mirrorToCloud(_ data: Data, _ file: SyncedFile, changed: Bool) {
        if let cloud = file.cloud, !changed, modificationDate(of: cloud) > modificationDate(of: file.local) { return }
        mirrorToCloud(data, file)
    }

    /// Writes a flat (non-scoped) file locally and to iCloud: the household
    /// index, profile, and completions. These are shared by every household,
    /// so while a fresh-install bootstrap is unreconciled with iCloud they
    /// stay local-only and cannot replace the user's synced copies.
    /// `replacing` makes this copy win even over one that wasn't read.
    private func writeGlobal(_ data: Data, _ name: String, replacing: Bool = false) throws {
        let file = globalFile(name)
        guard !isAwaitingCloudReconciliation else {
            try writeLocal(data, to: file.local)
            return
        }
        try writeFiles([fullWrite(data, to: file)], mirror: .all, replacing: replacing) { false }
    }

    @discardableResult
    private func saveGlobal(_ data: Data, _ name: String, replacing: Bool = false) -> Bool {
        do {
            try writeGlobal(data, name, replacing: replacing)
            return true
        } catch {
            logger.error("Could not save \(name, privacy: .public): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - iCloud copies this device hasn't read

    // A save never writes over an iCloud copy this device hasn't read: one
    // not downloaded, one that can't be read, or any while iCloud isn't
    // answering. It is saved locally and the file is held. The first load
    // that can read iCloud's copy joins the two (`UnreadCloudMerge`) and ends
    // the hold.

    /// Stored on this device as `.cloud-pending/<path>`, so a hold outlives a
    /// relaunch.
    private struct Hold: Codable {
        /// What this device held before its first save under the hold; nil
        /// when it had nothing. Kept for the first of files held together.
        var base: Data?
        var baseWasSynced = false
        /// Fingerprint of the local file before that save, or "" without one.
        /// While it still matches, the save never landed.
        var localBefore: String?
        /// The user replaced the data (a restored backup): this device's copy
        /// wins and is not joined with iCloud's.
        var replaces = false
        /// Stands for a hold whose file can't be read now: it stays.
        var isUnreadable = false

        /// This device had no copy of its own before the hold, so for the
        /// profile it is holding a stand-in rather than the user's.
        var hadNoCopy: Bool { base == nil && !replaces && !isUnreadable }

        enum CodingKeys: CodingKey { case base, baseWasSynced, localBefore, replaces }
    }

    private enum CloudAccess { case open, held, replace }

    private var isICloudConfigured: Bool { configuredICloudURL != nil }

    private var holdsURL: URL { documentsURL.appendingPathComponent(".cloud-pending", isDirectory: true) }

    private func hold(on path: String) -> Hold? {
        guard isHeld(path) else { return nil }
        guard let data = try? Data(contentsOf: holdsURL.appendingPathComponent(path)) else { return Hold(isUnreadable: true) }
        // A damaged hold still holds.
        return (try? decoder.decode(Hold.self, from: data)) ?? Hold()
    }

    private func isHeld(_ path: String) -> Bool {
        fileManager.fileExists(atPath: holdsURL.appendingPathComponent(path).path) && isICloudConfigured
    }

    private func setHold(_ hold: Hold, on file: SyncedFile) throws {
        try writeLocal(encoder.encode(hold), to: holdsURL.appendingPathComponent(file.path))
    }

    private func release(_ files: [SyncedFile]) {
        for file in files { try? fileManager.removeItem(at: holdsURL.appendingPathComponent(file.path)) }
    }

    /// Whether iCloud may hold a copy of `file` that what's in memory isn't
    /// based on.
    private func isUnread(_ file: SyncedFile) -> Bool {
        guard let cloud = file.cloud else { return isICloudConfigured }
        // The last: listed since the load that didn't find it.
        return unreadPaths.contains(file.path) || isUndownloaded(cloud)
            || (absentPaths.contains(file.path) && knownDates[cloud] == nil && fileManager.fileExists(atPath: cloud.path))
    }

    /// Call before writing `files` locally, which share one iCloud state: a
    /// crash must not leave a newer local copy without its hold. `sources`
    /// are the iCloud files a load takes them from, when not the same.
    private func cloudAccess(
        for files: [SyncedFile], sources: [SyncedFile]? = nil, replacing: Bool = false
    ) throws -> CloudAccess {
        guard let lead = files.first else { return .open }
        let current = hold(on: lead.path)
        if current?.replaces == true { return .replace }
        guard current != nil || (sources ?? files).contains(where: isUnread) else { return .open }
        // A replacement is recorded only once it is saved here (`writeFiles`).
        if current != nil { return replacing ? .replace : .held }
        let local = try? Data(contentsOf: lead.local)
        try setHold(Hold(base: syncedData[lead.path] ?? local, baseWasSynced: syncedData[lead.path] != nil,
                         localBefore: local.map(CloudMirror.fingerprint(of:)) ?? ""), on: lead)
        for file in files.dropFirst() { try setHold(Hold(), on: file) }
        logger.info("☁️ \(lead.path, privacy: .public) hasn't been read from iCloud; keeping changes on this device")
        return replacing ? .replace : .held
    }

    /// Replaces iCloud's copies, read or not, and ends their hold. Until that
    /// works the hold stays, so the next save or load tries again.
    private func replaceCloud(_ files: [(file: SyncedFile, data: Data)]) {
        do {
            for (file, data) in files {
                guard let cloud = file.cloud else { return }
                let placeholder = placeholderURL(of: cloud)
                if fileManager.fileExists(atPath: placeholder.path) { try fileManager.removeItem(at: placeholder) }
                // No bytes to keep, and a file written over it would take on
                // the permissions that made it unreadable.
                if failedReads.remove(cloud) != nil {
                    unreadableFiles.remove(cloud)
                    try fileManager.removeItem(at: cloud)
                }
                try writeCloud(data, to: file)
                unreadPaths.remove(file.path)
            }
            release(files.map(\.file))
        } catch {
            logger.error("Could not replace an iCloud copy: \(error.localizedDescription)")
        }
    }

    /// Loads held `files`, and joins them with iCloud's copy once it can be
    /// read. Nil when they aren't held. A copy that is gone, damaged or being
    /// replaced leaves this device's as it is; a damaged one is kept beside
    /// it as `.recovery-`. `read` takes this device's URLs, then iCloud's.
    private func loadHeld<Value>(
        _ files: [SyncedFile], sources: [SyncedFile]? = nil, read: (_ urls: [URL]) -> Value?,
        join: (_ hold: Hold, _ mine: Value?, _ cloud: Value) -> Value,
        willSave: (_ hold: Hold, _ joined: Value, _ mine: Value?) throws -> Void = { _, _, _ in },
        writes: (Value) throws -> [FileWrite]
    ) -> Value?? {
        guard let lead = files.first, var hold = hold(on: lead.path) else { return nil }
        let sources = sources ?? files
        let mine = read(files.map(\.local))
        for file in files { syncedData[file.path] = nil }
        // Joining without what was saved here would lose it.
        let canReadLocal = !hold.isUnreadable && !files.contains { failedReads.contains($0.local) }
        let local = try? Data(contentsOf: lead.local)
        if canReadLocal, !hold.replaces,
           hold.base != nil && mine == nil || local.map(CloudMirror.fingerprint(of:)) == hold.localBefore {
            // The save that began this hold never landed, or its file is
            // gone: nothing here counts as an edit or a deletion.
            hold.base = mine == nil ? nil : local
            hold.localBefore = nil
            if !isExporting { try? setHold(hold, on: lead) }
        }
        var canRead = canReadLocal && !sources.contains { $0.cloud.map(isUndownloaded) ?? true }
        var joined = mine
        if canRead, !hold.replaces {
            if let cloud = read(sources.compactMap(\.cloud)) { joined = join(hold, mine, cloud) }
            canRead = !sources.contains { $0.cloud.map(failedReads.contains) ?? true }
        }
        guard canRead else {
            unreadPaths.formUnion(sources.map(\.path))
            return .some(mine)
        }
        // Left for the load that puts the result in memory.
        guard !isExporting else { return .some(joined) }
        do {
            if let joined {
                // iCloud first: until it has the result, this device's copy
                // must stay comparable with the hold's base.
                let writes = try writes(joined)
                for write in writes { try writeCloud(write.cloud, to: write.file) }
                try willSave(hold, joined, mine)
                for write in writes { try writeLocal(write.local, to: write.file.local) }
            }
            unreadPaths.subtract(sources.map(\.path))
            release(files)
            logger.info("☁️ Joined \(lead.path, privacy: .public) with its iCloud copy")
        } catch {
            logger.error("Could not join \(lead.path, privacy: .public) with iCloud: \(error.localizedDescription)")
            for file in files { syncedData[file.path] = nil }
            unreadPaths.formUnion(sources.map(\.path))
            return .some(mine)
        }
        return .some(joined)
    }

    private func base<Value: Decodable>(_ type: Value.Type, of hold: Hold) -> Value? {
        hold.base.flatMap { try? decoder.decode(type, from: $0) }
    }

    /// Whether this device has none of the user's own copy of `files` yet.
    private func isMissing(_ files: [SyncedFile], sources: [SyncedFile]? = nil) -> Bool {
        guard let lead = files.first else { return false }
        if let hold = hold(on: lead.path) { return hold.base == nil && !hold.replaces }
        return !fileManager.fileExists(atPath: lead.local.path) && (sources ?? files).contains(where: isUnread)
    }

    /// What iCloud holds for the open workspace but this device has never had.
    struct MissingCloudData: Equatable {
        /// The loaded profile is a stand-in for the user's own.
        var profile = false
        /// The open household's chores or supply levels are incomplete.
        var household = false
        var any: Bool { profile || household }
    }

    func missingCloudData(for householdId: UUID, mirror: TaskMirror) -> MissingCloudData {
        guard isICloudConfigured else { return MissingCloudData() }
        return MissingCloudData(
            profile: !isAwaitingCloudReconciliation && isMissing([globalFile(Self.profileFilename)]),
            household: isMissing(taskFiles(householdId, mirror: mirror))
                || isMissing([householdFile(Self.supplyStockFilename, householdId: householdId, mirror: mirror)],
                             sources: [supplyStockSource(householdId, mirror: mirror)])
        )
    }

    /// Whether a first launch should wait for these downloads, which this
    /// requests. Not once anything was saved here instead.
    func isFirstDownloadPending(for householdId: UUID, mirror: TaskMirror) -> Bool {
        let files = [globalFile(Self.profileFilename)] + taskFiles(householdId, mirror: mirror)
            + [supplyStockSource(householdId, mirror: mirror)]
        // Every one is checked, so that all downloads start.
        return !files.filter { file in
            !fileManager.fileExists(atPath: file.local.path) && file.cloud.map(isUndownloaded) ?? false
        }.isEmpty
    }

    // MARK: - Changes from another device

    /// What a load reads only for the open household.
    private static let openHouseholdFilenames = ["tasks.json", "task_planning.json", supplyStockFilename]

    /// The iCloud files a workspace load reads, whether or not they exist:
    /// the shared ones, every household's history, and the active
    /// household's tasks and supplies. Empty while iCloud is stalled.
    private func workspaceCloudFiles(active: UUID, mirrors: [UUID: TaskMirror]) -> [(url: URL, path: String)] {
        cloudCopies(Self.globalFilenames.map(globalFile))
            + mirrors.flatMap { householdCloudFiles([Self.completionsFilename], householdId: $0.key, mirror: $0.value) }
            + householdCloudFiles(Self.openHouseholdFilenames, householdId: active, mirror: mirrors[active] ?? .all)
    }

    private func householdCloudFiles(_ names: [String], householdId: UUID, mirror: TaskMirror) -> [(url: URL, path: String)] {
        cloudCopies(names.map { householdFile($0, householdId: householdId, mirror: mirror) })
    }

    private func cloudCopies(_ files: [SyncedFile]) -> [(url: URL, path: String)] {
        files.compactMap { file in file.cloud.map { ($0, file.path) } }
    }

    /// Counts a household's iCloud files under `mirror` as known where this
    /// device never read or wrote them, without loading them.
    func disregardUnreadCloudFiles(of householdId: UUID, mirror: TaskMirror) {
        let names = [Self.completionsFilename] + Self.openHouseholdFilenames
        for (url, _) in householdCloudFiles(names, householdId: householdId, mirror: mirror)
            where knownDates[url] == nil && fileManager.fileExists(atPath: url.path) {
            knownDates[url] = modificationDate(of: url)
        }
    }

    /// Whether the caller must reload before changing the workspace, because
    /// iCloud holds a copy this device has neither read nor written. Each
    /// copy is claimed once: one the reload skips or can't decode doesn't ask
    /// for another reload on every later change.
    ///
    /// Compares dates for any difference, not for newer ones: the other
    /// device's clock may be behind. A missing file is no change.
    func claimUnloadedCloudChanges(active: UUID, mirrors: [UUID: TaskMirror]) -> Bool {
        let files = workspaceCloudFiles(active: active, mirrors: mirrors)
        var changed: [URL: Date] = [:]
        for (url, _) in files where fileManager.fileExists(atPath: url.path) {
            let date = modificationDate(of: url)
            if date != knownDates[url] { changed[url] = date }
        }
        guard !changed.isEmpty else { return false }
        // A reload takes every file again, so one loaded before that can't be
        // read now would come back stale or empty. Keep what is in memory,
        // ask again at the next change, and let a save that replaces an
        // unread copy keep it as a recovery file. A held file is safe: its
        // local copy has everything that is in memory.
        let lost = files.filter { url, path in
            knownDates[url] != nil && !isHeld(path) && !canReload(url, changed: changed[url] != nil)
        }
        guard lost.isEmpty else {
            unreadableFiles.formUnion(changed.keys)
            return false
        }
        knownDates.merge(changed) { $1 }
        return true
    }

    /// Whether a reload could read `url`. A placeholder's download is only
    /// requested; an evicted file that kept its name downloads when read.
    private func canReload(_ url: URL, changed: Bool) -> Bool {
        guard fileManager.fileExists(atPath: url.path) else {
            return !isUndownloaded(url)
        }
        guard changed || !Self.isDownloaded(url) else { return true }
        let date = modificationDate(of: url)
        guard let data = try? Data(contentsOf: url) else {
            unreadableFiles.insert(url)
            return false
        }
        if (try? JSONSerialization.jsonObject(with: data)) != nil { return true }
        // Damaged, and it may stay so: hold back this reload only.
        knownDates[url] = date
        return false
    }

    // MARK: - Fresh-install bootstrap reconciliation

    /// Shared (non-household) files a fresh bootstrap must never mirror over.
    private static let indexFilename = "households.json"
    private static let profileFilename = "profile.json"
    private static let globalFilenames = [indexFilename, profileFilename, completionsFilename]

    /// Present while a locally created bootstrap index has not yet been
    /// reconciled with iCloud. Persisted so a relaunch keeps the guard.
    private var reconciliationMarkerURL: URL { documentsURL.appendingPathComponent(".cloud-reconciliation-pending") }

    /// Cached marker state; the file is read once and kept in step by
    /// `saveBootstrapHouseholdIndex` / `clearReconciliationMarker`.
    private lazy var reconciliationMarkerExists = fileManager.fileExists(atPath: reconciliationMarkerURL.path)

    var isAwaitingCloudReconciliation: Bool {
        reconciliationMarkerExists && configuredICloudURL != nil
    }

    /// Whether iCloud holds `name`, either downloaded or as a `.name.icloud` placeholder.
    private func cloudEntry(_ name: String, in iCloudURL: URL) -> (file: Bool, placeholder: Bool) {
        (
            fileManager.fileExists(atPath: iCloudURL.appendingPathComponent(name).path),
            fileManager.fileExists(atPath: placeholderURL(of: iCloudURL.appendingPathComponent(name)).path)
        )
    }

    private func placeholderURL(of url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// Whether iCloud holds `url` without a readable copy yet (a
    /// placeholder, or a download still in progress). Starts the download.
    private func isUndownloaded(_ url: URL) -> Bool {
        let entry = cloudEntry(url.lastPathComponent, in: url.deletingLastPathComponent())
        guard entry.placeholder || (entry.file && !Self.isDownloaded(url)) else { return false }
        if usesSystemICloud { try? fileManager.startDownloadingUbiquitousItem(at: url) }
        return true
    }

    /// Whether the iCloud container may already hold a household index that
    /// has not downloaded yet (a placeholder, or a file whose download has
    /// not finished). Starts downloading the shared files as a side effect.
    func cloudMayHoldUndownloadedIndex() -> Bool {
        guard let iCloudURL else { return false }
        if usesSystemICloud {
            for name in Self.globalFilenames {
                let entry = cloudEntry(name, in: iCloudURL)
                guard entry.file || entry.placeholder else { continue }
                try? fileManager.startDownloadingUbiquitousItem(at: iCloudURL.appendingPathComponent(name))
            }
        }
        return isUndownloaded(iCloudURL.appendingPathComponent(Self.indexFilename))
    }

    private static func isDownloaded(_ url: URL) -> Bool {
        let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
        // Non-ubiquitous files (tests, iCloud off) report no status.
        return status == nil || status == .current || status == .downloaded
    }

    /// First-launch index, written locally only. It is mirrored to iCloud
    /// only once iCloud is known to hold no index of its own
    /// (`finishCloudReconciliationIfRemoteEmpty`).
    func saveBootstrapHouseholdIndex(_ index: HouseholdIndex) {
        beginCloudReconciliation()
        saveHouseholdIndex(index)
    }

    func beginCloudReconciliation() {
        // A stalled iCloud Drive may still hold the user's index, so the
        // bootstrap waits to reconcile whenever iCloud is set up at all.
        if configuredICloudURL != nil {
            try? fileManager.createDirectory(at: documentsURL, withIntermediateDirectories: true)
            fileManager.createFile(atPath: reconciliationMarkerURL.path, contents: Data())
            reconciliationMarkerExists = true
        }
    }

    /// Called once iCloud has reported what it holds. With no remote index,
    /// the local bootstrap becomes the synced copy. With one, nothing is
    /// mirrored; the next load adopts the remote index.
    func finishCloudReconciliationIfRemoteEmpty() {
        guard isAwaitingCloudReconciliation, let iCloudURL else { return }
        let remote = cloudEntry(Self.indexFilename, in: iCloudURL)
        guard !remote.file, !remote.placeholder else { return }
        let files = Self.globalFilenames.map(globalFile).filter { fileManager.fileExists(atPath: $0.local.path) }
        let unread = files.filter { file in
            isUnread(file) || file.cloud.map {
                fileManager.fileExists(atPath: $0.path) && knownDates[$0] != modificationDate(of: $0)
            } ?? true
        }
        do {
            for file in unread { try setHold(bootstrapHold(on: file), on: file) }
        } catch {
            logger.error("Could not finish iCloud reconciliation: \(error.localizedDescription)")
            return
        }
        for file in files where !isHeld(file.path) {
            if let data = try? Data(contentsOf: file.local) { mirrorToCloud(data, file) }
        }
        clearReconciliationMarker()
        logger.info("☁️ No remote household index; mirrored the local bootstrap to iCloud")
    }

    /// A remote index wins over an unmirrored bootstrap regardless of file
    /// dates. The bootstrap's shared files are kept as recovery copies so the
    /// remote profile and completions load instead. Its profile stays in use,
    /// held, until the user's own can be read.
    ///
    /// False when that couldn't all be recorded: the bootstrap then stays in
    /// use, unreconciled, and the next load tries again. The index moves last,
    /// so a failure never leaves the bootstrap without one.
    private func adoptRemoteIndexOverBootstrap() -> Bool {
        do {
            for name in [Self.profileFilename, Self.completionsFilename, Self.indexFilename] {
                let file = globalFile(name)
                guard fileManager.fileExists(atPath: file.local.path), let root = iCloudURL else { continue }
                let remote = cloudEntry(name, in: root)
                guard remote.file || remote.placeholder else { continue }
                if name == Self.profileFilename {
                    try setHold(bootstrapHold(on: file), on: file)
                } else {
                    try setAside(file.local)
                }
            }
        } catch {
            logger.error("Could not set the first-launch files aside: \(error.localizedDescription)")
            return false
        }
        clearReconciliationMarker()
        logger.info("☁️ Adopted the synced household index over a fresh-install bootstrap")
        return true
    }

    /// A first launch can read a shared file, such as the user's own profile,
    /// before the index. That copy is the base, so it isn't taken for a stand-in.
    private func bootstrapHold(on file: SyncedFile) -> Hold {
        Hold(base: syncedData[file.path], baseWasSynced: syncedData[file.path] != nil)
    }

    private func setAside(_ local: URL) throws {
        try fileManager.moveItem(at: local, to: local.appendingPathExtension("bootstrap-\(UUID().uuidString)"))
    }

    private func clearReconciliationMarker() {
        try? fileManager.removeItem(at: reconciliationMarkerURL)
        reconciliationMarkerExists = false
    }

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    /// Sorted keys keep the bytes stable so unchanged saves are skipped.
    private let compactEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private let decoder = TaskStore.makeDecoder()

    nonisolated private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    // MARK: - Tasks (legacy flat layout — used only by migration)

    func loadTasksLegacy() -> [HouseholdTask]? {
        loadValid([HouseholdTask].self, local: tasksURL, cloud: cloudURL(for: "tasks.json"),
                  validate: Self.uniqueIDs)?.value
    }

    // MARK: - Tasks (per-household scoped)

    /// The iCloud name of a household file. A `.privateOnly` copy is
    /// partial, so it gets its own name: a device that still treats the
    /// household as unshared (or stops sharing it before the full copy is
    /// back) must never load it as the whole list.
    private static func cloudFilename(_ name: String, mirror: TaskMirror) -> String {
        mirror == .all ? name : "private_" + name
    }

    /// One household's records under `mirror`. `read(includeCloud)` loads the
    /// newest readable copy, considering the iCloud one only when asked, and
    /// says whether it was the iCloud one.
    /// With `.privateOnly`, shared records come from the local copy alone:
    /// CloudKit delivers them, and a full iCloud copy left from before
    /// sharing must not override that. Private records come from whichever
    /// of the local copy and the private iCloud copy is newer, and win over
    /// a shared local copy of the same record: the user made it personal on
    /// another device. Everything in the private iCloud copy is private, so
    /// `fromPrivateCopy` may mark it so (older builds chose those records by
    /// id). Nil when no copy could be read.
    private func loadMirrored<Value: Identifiable>(
        mirror: TaskMirror,
        isPrivate: (Value) -> Bool,
        fromPrivateCopy: (Value) -> Value = { $0 },
        read: (_ includeCloud: Bool) -> (values: [Value], fromCloud: Bool)?
    ) -> [Value]? where Value.ID == UUID {
        guard mirror != .all else { return read(true)?.values }
        let local = read(false)?.values
        guard let newest = read(true) ?? local.map({ ($0, false) }) else { return nil }
        let privateRecords = (newest.fromCloud ? newest.values.map(fromPrivateCopy) : newest.values).filter(isPrivate)
        return replacingPrivate(in: local ?? [], with: privateRecords, isPrivate: isPrivate)
    }

    /// `records` with these private ones, which win over a shared copy.
    private func replacingPrivate<Value: Identifiable>(
        in records: [Value], with privateRecords: [Value], isPrivate: (Value) -> Bool
    ) -> [Value] where Value.ID == UUID {
        let privateIDs = Set(privateRecords.map(\.id))
        return records.filter { !isPrivate($0) && !privateIDs.contains($0.id) } + privateRecords
    }

    /// Whether `current`'s private records are the ones the previous local
    /// copy held (both already narrowed to private records). Compared
    /// re-encoded, in id order, so a reordering or a save's date rounding is
    /// no change.
    private func samePrivateRecords<Value: Codable & Identifiable>(
        _ current: [Value], asIn previous: [Value]?
    ) -> Bool where Value.ID == UUID {
        guard let previous else { return false }
        let fingerprint = { (values: [Value]) in try? self.compactEncoder.encode(values.sorted { $0.id.uuidString < $1.id.uuidString }) }
        let old = fingerprint(previous)
        return old != nil && old == fingerprint(current)
    }

    /// Writes `files`, one household's or a shared one, locally and their
    /// `mirror` share to iCloud (under `cloudFilename`). A `.privateOnly` save whose private
    /// records are unchanged (`samePrivate`) leaves a newer private iCloud
    /// copy alone, even when its shared records changed: another device on
    /// this Apple ID wrote that copy, say by making a task personal, which a
    /// CloudKit pull here then removed as a deleted shared task. Mirroring
    /// would replace the other device's private records with stale ones.
    /// The local copy then keeps its old date, so the next load still takes
    /// the newer iCloud private records.
    ///
    /// `forceCloudMirror` replaces the iCloud copy whatever its date: the
    /// caller changed what belongs in it without necessarily changing the
    /// local bytes. It doesn't replace a copy this device hasn't read, unless
    /// the save is `replacing` the household's data (see `CloudAccess`).
    private func writeFiles(
        _ files: [FileWrite], sources: [SyncedFile]? = nil, mirror: TaskMirror,
        forceCloudMirror: Bool = false, replacing: Bool = false, samePrivate: () -> Bool
    ) throws {
        switch try cloudAccess(for: files.map(\.file), sources: sources, replacing: replacing) {
        case .held:
            for write in files { try writeLocal(write.local, to: write.file.local) }
            return
        case .replace:
            for write in files { try writeLocal(write.local, to: write.file.local) }
            for write in files where hold(on: write.file.path)?.replaces != true {
                try setHold(Hold(replaces: true), on: write.file)
            }
            replaceCloud(files.map { ($0.file, $0.cloud) })
            return
        case .open: break
        }
        let forced = forceCloudMirror || replacing
        let defersToCloud = !forced && mirror == .privateOnly && files.first.map { first in
            first.file.cloud.map { modificationDate(of: $0) > modificationDate(of: first.file.local) } ?? false
        } == true && samePrivate()
        for write in files {
            let local = write.file.local
            if defersToCloud {
                let date = modificationDate(of: local)
                if try writeLocal(write.local, to: local) {
                    try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: local.path)
                }
            } else {
                let changed = try writeLocal(write.local, to: local)
                mirrorToCloud(write.cloud, write.file, changed: changed || forced)
            }
        }
    }

    private typealias FileWrite = (file: SyncedFile, local: Data, cloud: Data)

    private func fullWrite(_ data: Data, to file: SyncedFile) -> FileWrite { (file, data, data) }

    /// Joins records under `mirror`. Only private ones are joined with the
    /// private iCloud copy, as in `loadMirrored`.
    private func joinRecords<Value: Codable & Identifiable>(
        _ hold: Hold, mine: [Value]?, cloud: [Value], mirror: TaskMirror, isPrivate: (Value) -> Bool,
        fromPrivateCopy: (Value) -> Value = { $0 },
        combine: (Value, Value, Value) -> Value = { _, mine, _ in mine }
    ) -> [Value] where Value.ID == UUID {
        let mine = mine ?? [], original = base([Value].self, of: hold) ?? []
        let joined = UnreadCloudMerge.records(
            base: .init(value: original.filter(isPrivate), wasSynced: hold.baseWasSynced),
            mine: mine.filter(isPrivate),
            cloud: mirror == .all ? cloud : cloud.map(fromPrivateCopy).filter(isPrivate),
            combine: combine
        )
        return replacingPrivate(in: mine, with: joined, isPrivate: isPrivate)
    }

    func loadTasks(for householdId: UUID, mirror: TaskMirror) -> [HouseholdTask] {
        let files = taskFiles(householdId, mirror: mirror)
        let held = loadHeld(
            files,
            read: { readTasks($0[0], planning: $0[1]) },
            join: { hold, mine, cloud in
                joinRecords(hold, mine: mine, cloud: cloud, mirror: mirror, isPrivate: mirror.carries,
                            combine: UnreadCloudMerge.task)
            },
            writes: { try taskFileWrites($0, for: householdId, mirror: mirror) }
        )
        let loaded = held ?? loadMirrored(mirror: mirror, isPrivate: mirror.carries) { includeCloud in
            guard includeCloud else { return readTasks(files[0].local, planning: files[1].local).map { ($0, false) } }
            return loadTaskFiles(loadSynced([HouseholdTask].self, files[0], validate: Self.uniqueIDs),
                                 planning: loadSynced([TaskPlanningMetadata].self, files[1])?.value)
                .map { ($0.tasks, $0.url != files[0].local) }
        }
        var tasks = loaded ?? []
        if let adopted = adoptingReplacedProfile(tasks) {
            tasks = adopted
            if !isExporting { saveTasks(tasks, for: householdId, mirror: mirror) }
        }
        logger.info("Loaded \(tasks.count) tasks for household \(householdId.uuidString, privacy: .public)")
        return tasks
    }

    /// A copy of `tasks.json` with its planning sidecar restored, and where
    /// it was read from.
    private func loadTaskFiles(
        _ loaded: (value: [HouseholdTask], data: Data, recovered: Bool, url: URL)?, planning: [TaskPlanningMetadata]?
    ) -> (tasks: [HouseholdTask], url: URL)? {
        guard let loaded else { return nil }
        let sourceFields = (try? decoder.decode([StoredTaskPlanningFields].self, from: loaded.data)) ?? []
        return (Self.restoringPlanningMetadata(loaded.value, sourceFields: sourceFields, metadata: planning ?? []), loaded.url)
    }

    private func readTasks(_ tasks: URL, planning: URL) -> [HouseholdTask]? {
        loadTaskFiles(read([HouseholdTask].self, at: tasks, validate: Self.uniqueIDs),
                      planning: read([TaskPlanningMetadata].self, at: planning)?.value)?.tasks
    }

    /// `tasks.json` and its planning sidecar, which are read and held together.
    private func taskFiles(_ householdId: UUID, mirror: TaskMirror) -> [SyncedFile] {
        ["tasks.json", "task_planning.json"].map { householdFile($0, householdId: householdId, mirror: mirror) }
    }

    private func encodedTaskFiles(_ tasks: [HouseholdTask]) throws -> (tasks: Data, planning: Data) {
        guard Set(tasks.map(\.id)).count == tasks.count else { throw StorageError.invalidData }
        let metadata = tasks.map { task in
            TaskPlanningMetadata(
                id: task.id,
                room: HouseholdTask.normalizedRoom(task.room),
                scheduleFrequency: task.frequency,
                legacyCategorySnapshot: task.category.rawValue,
                legacyFrequencySnapshot: task.frequency == .unscheduled
                    ? TaskFrequency.weekly.rawValue
                    : task.frequency.rawValue
            )
        }
        return (try encoder.encode(tasks), try encoder.encode(metadata))
    }

    private func taskFileWrites(
        _ tasks: [HouseholdTask], for householdId: UUID, mirror: TaskMirror
    ) throws -> [FileWrite] {
        let local = try encodedTaskFiles(tasks)
        let cloud = mirror == .all ? local : try encodedTaskFiles(tasks.filter(mirror.carries))
        let files = taskFiles(householdId, mirror: mirror)
        return [(files[0], local.tasks, cloud.tasks), (files[1], local.planning, cloud.planning)]
    }

    @discardableResult
    func saveTasks(_ tasks: [HouseholdTask], for householdId: UUID, mirror: TaskMirror) -> Bool {
        do {
            try writeTaskFiles(tasks, for: householdId, mirror: mirror)
            logger.info("Saved \(tasks.count) tasks for household \(householdId.uuidString, privacy: .public)")
            return true
        } catch {
            logger.error("Could not save tasks for household \(householdId.uuidString, privacy: .public): \(error.localizedDescription)")
            return false
        }
    }

    private func writeTaskFiles(
        _ tasks: [HouseholdTask], for householdId: UUID, mirror: TaskMirror, replacing: Bool = false
    ) throws {
        try writeFiles(taskFileWrites(tasks, for: householdId, mirror: mirror), mirror: mirror, replacing: replacing) {
            samePrivateRecords(tasks.filter(mirror.carries),
                               asIn: readTasks(scopedLocal("tasks.json", householdId: householdId),
                                               planning: scopedLocal("task_planning.json", householdId: householdId))?
                                   .filter(mirror.carries))
        }
    }

    /// Joining/merging may only retire a source after every destination file
    /// is safely on disk. Cloud availability never determines local durability.
    func saveWorkspaceReliably(
        tasks: [HouseholdTask],
        supplyStock: [String: SupplyStock],
        for householdId: UUID,
        mirror: TaskMirror,
        replacing: Bool = false
    ) throws {
        try writeTaskFiles(tasks, for: householdId, mirror: mirror, replacing: replacing)
        try writeSupplyStock(
            supplyStock,
            for: householdId,
            mirror: mirror,
            sharedSupplies: DataStore.sharedSupplyNames(in: tasks),
            replacing: replacing
        )
    }

    /// Writes all of a household's records to iCloud once CloudKit no longer
    /// carries its shared ones. `open` is what the app has in memory for the
    /// open household; any other one is read from its files. Replaces the
    /// full copies left from before it was shared, read or not: they are older.
    ///
    /// Writes nothing if the home's personal records never reached this device
    /// or its own copy is damaged, so a partial list can't replace another
    /// device's full one.
    func saveFullCopy(
        of householdId: UUID,
        open: (tasks: [HouseholdTask], supplyStock: [String: SupplyStock])?,
        completions: [TaskCompletion]
    ) {
        guard !missingCloudData(for: householdId, mirror: .privateOnly).household,
              !defersCompletions(householdId, mirror: .privateOnly),
              let records = open ?? backupRecords(of: householdId, mirror: .privateOnly) else {
            logger.warning("☁️ No full copy of household \(householdId.uuidString, privacy: .public) on this device to save to iCloud")
            return
        }
        do {
            try saveWorkspaceReliably(
                tasks: records.tasks, supplyStock: records.supplyStock, for: householdId, mirror: .all, replacing: true
            )
            let own = completions.filter { $0.householdId == householdId }
            try writeCompletions(own, encoded: compactEncoder.encode(own), for: householdId, mirror: .all, replacing: true)
        } catch {
            logger.error("Could not save all of household \(householdId.uuidString, privacy: .public) to iCloud: \(error.localizedDescription)")
        }
    }

    static func restoringPlanningMetadata(
        _ tasks: [HouseholdTask],
        sourceFields: [StoredTaskPlanningFields],
        metadata: [TaskPlanningMetadata]
    ) -> [HouseholdTask] {
        let sourceByID = sourceFields.reduce(into: [UUID: StoredTaskPlanningFields]()) { result, fields in
            if result[fields.id] == nil { result[fields.id] = fields }
        }
        let metadataByID = metadata.reduce(into: [UUID: TaskPlanningMetadata]()) { result, fields in
            if result[fields.id] == nil { result[fields.id] = fields }
        }

        return tasks.map { task in
            guard let source = sourceByID[task.id], let saved = metadataByID[task.id] else {
                return task
            }
            var restored = task
            let legacyCategoryWasEdited = source.category != saved.legacyCategorySnapshot
            if !source.hasRoom && !legacyCategoryWasEdited {
                restored.room = HouseholdTask.normalizedRoom(saved.room)
            }
            let legacyFrequencyWasEdited = source.frequency != saved.legacyFrequencySnapshot
            if !source.hasScheduleFrequency && !legacyFrequencyWasEdited {
                restored.frequency = saved.scheduleFrequency
            }
            return restored
        }
    }

    // MARK: - Profile

    func loadProfile() -> UserProfile {
        let file = globalFile(Self.profileFilename)
        let held = loadHeld(
            [file],
            read: { read(UserProfile.self, at: $0[0])?.value },
            join: { hold, mine, cloud in
                mine.map { UnreadCloudMerge.profile(base: base(UserProfile.self, of: hold), mine: $0, cloud: cloud) } ?? cloud
            },
            willSave: { hold, profile, mine in
                guard let mine, mine.id != profile.id else { return }
                // A real profile replaced elsewhere (a restored backup) keeps
                // its own chores and history.
                if hold.hadNoCopy { try recordReplacedProfile(mine.id, by: profile.id) }
                try setAside(file.local)
            },
            writes: { [fullWrite(try encoder.encode($0), to: file)] }
        )
        let loaded = held.map { $0.map { (value: $0, recovered: false) } }
            ?? loadSynced(UserProfile.self, file).map { (value: $0.value, recovered: $0.recovered) }
        guard let loaded else {
            var profile = UserProfile()
            profile.name = UserProfile.defaultPlayerName()
            // Missing data is a fresh install; unreadable data needs recovery.
            // Do not replace the latter with a newly generated identity. One
            // iCloud hasn't delivered yet only stands in for the user's own.
            if !fileManager.fileExists(atPath: file.local.path),
               isUnread(file) || file.cloud.map({ !fileManager.fileExists(atPath: $0.path) }) ?? true {
                saveProfile(profile)
            }
            return profile
        }
        var profile = loaded.value
        if profile.name == "Player 1" || profile.name.isEmpty {
            let suggested = UserProfile.defaultPlayerName()
            if !suggested.isEmpty && suggested != profile.name {
                profile.name = suggested
                if !loaded.recovered { saveProfile(profile) }
            }
        }
        return profile
    }

    @discardableResult
    func saveProfile(_ profile: UserProfile, replacing: Bool = false) -> Bool {
        guard let data = try? encoder.encode(profile) else { return false }
        return saveGlobal(data, Self.profileFilename, replacing: replacing)
    }

    /// The stand-in profile's chores and completions become the user's own,
    /// and the next load takes it out of the households.
    private func recordReplacedProfile(_ standIn: UUID, by id: UUID) throws {
        var state = loadDeviceState()
        state.replacedProfileIDs = (state.replacedProfileIDs ?? [:]).merging([standIn: id]) { $1 }
        state.pendingRemovedProfileIDs = (state.pendingRemovedProfileIDs ?? []).union([standIn])
        guard writeDeviceState(state) else { throw StorageError.verificationFailed }
    }

    private var replacedProfileIDs: [UUID: UUID]? { exportedProfileIDs ?? loadDeviceState().replacedProfileIDs }

    /// `tasks` with the stand-in's ids replaced; nil when none has one. The
    /// caller saves the result: other devices don't know the stand-in.
    private func adoptingReplacedProfile(_ tasks: [HouseholdTask]) -> [HouseholdTask]? {
        guard let replaced = replacedProfileIDs, tasks.contains(where: {
            $0.createdBy.map { replaced[$0] != nil } ?? false || $0.defaultAssigneeId.map { replaced[$0] != nil } ?? false
        }) else { return nil }
        return tasks.map { task in
            var task = task
            if let id = task.createdBy.flatMap({ replaced[$0] }) { task.createdBy = id }
            if let id = task.defaultAssigneeId.flatMap({ replaced[$0] }) { task.defaultAssigneeId = id }
            return task
        }
    }

    private func adoptingReplacedProfile(_ completions: [TaskCompletion]) -> [TaskCompletion]? {
        guard let replaced = replacedProfileIDs, completions.contains(where: {
            $0.profileId.map { replaced[$0] != nil } ?? false
        }) else { return nil }
        return completions.map { completion in
            var completion = completion
            if let id = completion.profileId.flatMap({ replaced[$0] }) { completion.profileId = id }
            return completion
        }
    }

    // MARK: - Completions

    // Each household keeps its history in `households/<id>/completions.json`,
    // mirrored like its tasks (`TaskMirror`). The global `completions.json`
    // keeps only history that belongs to no listed household. Builds before
    // the split wrote everything there, so a household with no file of its
    // own yet still reads its history from the global file (keeping that file
    // once as `completions.json.pre-split`); its next save moves it.

    private static let completionsFilename = "completions.json"
    private static func uniqueIDs<Value: Identifiable>(_ values: [Value]) -> Bool { Set(values.map(\.id)).count == values.count }

    /// Bytes last written per household history file, and the iCloud copy they
    /// went with, so an unchanged household costs no disk read on save.
    private var writtenCompletions: [UUID: WrittenCompletions] = [:]

    private struct WrittenCompletions: Equatable {
        let data: Data
        let mirror: TaskMirror
    }

    /// The ids in the global history as last loaded, which may be an old copy.
    /// Anything else a deferred household holds was added here.
    private var loadedGlobalCompletionIDs: Set<UUID> = []

    /// `DeviceState.deferredCompletions`, held here too so that a failed write
    /// neither loses one nor brings back one since undone.
    private lazy var deferredCompletions = loadDeviceState().deferredCompletions ?? []

    private func loadHouseholdCompletions(_ householdId: UUID, mirror: TaskMirror) -> [TaskCompletion]? {
        let file = householdFile(Self.completionsFilename, householdId: householdId, mirror: mirror)
        if let held = loadHeldCompletions(file, mirror: mirror) { return held }
        return loadMirrored(mirror: mirror, isPrivate: mirror.carries, fromPrivateCopy: \.asPersonal) { includeCloud in
            let loaded = includeCloud
                ? loadSynced([TaskCompletion].self, file, validate: Self.uniqueIDs)
                : read([TaskCompletion].self, at: file.local, validate: Self.uniqueIDs)
            return loaded.map { ($0.value, $0.url != file.local) }
        }
    }

    private func loadHeldCompletions(_ file: SyncedFile, mirror: TaskMirror) -> [TaskCompletion]?? {
        loadHeld(
            [file],
            read: { read([TaskCompletion].self, at: $0[0], validate: Self.uniqueIDs)?.value },
            join: { hold, mine, cloud in
                joinRecords(hold, mine: mine, cloud: cloud, mirror: mirror, isPrivate: mirror.carries, fromPrivateCopy: \.asPersonal)
            },
            writes: { [try completionsWrite($0, to: file, mirror: mirror)] }
        )
    }

    private func completionsWrite(_ completions: [TaskCompletion], to file: SyncedFile, mirror: TaskMirror) throws -> FileWrite {
        let data = try compactEncoder.encode(completions)
        return (file, data, mirror == .all ? data : try compactEncoder.encode(completions.filter(mirror.carries)))
    }

    /// A household whose history iCloud holds but has not downloaded yet.
    /// Already held history doesn't count.
    private func isDownloadingCompletions(_ householdId: UUID, mirror: TaskMirror) -> Bool {
        let file = householdFile(Self.completionsFilename, householdId: householdId, mirror: mirror)
        guard let cloud = file.cloud, !isHeld(file.path) else { return false }
        return isUndownloaded(cloud)
    }

    /// A downloading history with no local file stays in the global one, so
    /// a save can't replace it with a partial list. With a local file, the
    /// save is held like any other unread copy (`cloudAccess`).
    private func defersCompletions(_ householdId: UUID, mirror: TaskMirror) -> Bool {
        isDownloadingCompletions(householdId, mirror: mirror)
            && !fileManager.fileExists(atPath: scopedLocal(Self.completionsFilename, householdId: householdId).path)
    }

    /// Every completion: each listed household's own file, plus the global
    /// file's history for households without one yet and for none, plus
    /// those still waiting for a download (`keepDeferredCompletions`).
    func loadCompletions(mirrors: [UUID: TaskMirror]) -> [TaskCompletion] {
        let globalFile = globalFile(Self.completionsFilename)
        let global = (loadHeldCompletions(globalFile, mirror: .all)
            ?? loadSynced([TaskCompletion].self, globalFile, validate: Self.uniqueIDs)?.value) ?? []
        loadedGlobalCompletionIDs = Set(global.map(\.id))
        var split = Set<UUID>()
        var loaded: [TaskCompletion] = []
        writtenCompletions = [:]
        for (householdId, mirror) in mirrors {
            guard let own = loadHouseholdCompletions(householdId, mirror: mirror) else { continue }
            split.insert(householdId)
            loaded += own
        }
        let loadedIDs = Set(loaded.map(\.id))
        let fromGlobal = global.filter { !loadedIDs.contains($0.id) && !($0.householdId.map(split.contains) ?? false) }
        if fromGlobal.contains(where: { $0.householdId.map { mirrors[$0] != nil } ?? false }) {
            let copy = completionsURL.appendingPathExtension("pre-split")
            if !fileManager.fileExists(atPath: copy.path) { try? fileManager.copyItem(at: completionsURL, to: copy) }
        }
        var all = loaded + fromGlobal
        if !deferredCompletions.isEmpty {
            let allIDs = Set(all.map(\.id))
            all += deferredCompletions.filter { !allIDs.contains($0.id) }
        }
        guard let adopted = adoptingReplacedProfile(all) else { return all }
        if !isExporting { saveCompletions(adopted, mirrors: mirrors) }
        return adopted
    }

    @discardableResult
    func saveCompletions(_ completions: [TaskCompletion], mirrors: [UUID: TaskMirror], restoring: Bool = false) -> Bool {
        let writable = mirrors.filter { !defersCompletions($0.key, mirror: $0.value) }
        var failed = Set<UUID>()
        let byHousehold = Dictionary(grouping: completions.filter { $0.householdId.map { writable[$0] != nil } ?? false },
                                     by: { $0.householdId! })
        // The history grows without bound; skip pretty-printing it.
        for (householdId, mirror) in writable {
            let own = byHousehold[householdId] ?? []
            do {
                let data = try compactEncoder.encode(own)
                // A restore must verify even a cached file and explicitly
                // replace history that exists only in iCloud with an empty list.
                if !restoring {
                    guard writtenCompletions[householdId] != WrittenCompletions(data: data, mirror: mirror) else { continue }
                    if own.isEmpty, !fileManager.fileExists(atPath: scopedLocal(Self.completionsFilename, householdId: householdId).path) { continue }
                }
                try writeCompletions(own, encoded: data, for: householdId, mirror: mirror, replacing: restoring)
            } catch {
                logger.error("Could not save completions for household \(householdId.uuidString, privacy: .public): \(error.localizedDescription)")
                failed.insert(householdId)
            }
        }
        let deferred = Set(mirrors.keys).subtracting(writable.keys)
        let recorded = keepDeferredCompletions(completions, deferred: deferred, saved: Set(writable.keys).subtracting(failed))
        let global = completions.filter { $0.householdId.map { writable[$0] == nil } ?? true }
        guard let data = try? compactEncoder.encode(global) else { return false }
        return saveGlobal(data, Self.completionsFilename, replacing: restoring) && recorded && deferred.isEmpty && failed.isEmpty
    }

    /// Writes one household's history, already encoded as `data`.
    private func writeCompletions(
        _ own: [TaskCompletion], encoded data: Data, for householdId: UUID, mirror: TaskMirror, replacing: Bool
    ) throws {
        let file = householdFile(Self.completionsFilename, householdId: householdId, mirror: mirror)
        let cloud = mirror == .all ? data : try compactEncoder.encode(own.filter(mirror.carries))
        try writeFiles([(file, data, cloud)], mirror: mirror, replacing: replacing) {
            samePrivateRecords(own.filter(mirror.carries),
                               asIn: loadValid([TaskCompletion].self, local: file.local, cloud: nil)?.value.filter(mirror.carries))
        }
        writtenCompletions[householdId] = WrittenCompletions(data: data, mirror: mirror)
    }

    /// A deferred household's own file, once downloaded, takes precedence over
    /// the global one. So what was added while waiting is also kept in the
    /// device state, until that file has been saved with it.
    private func keepDeferredCompletions(_ completions: [TaskCompletion], deferred: Set<UUID>, saved: Set<UUID>) -> Bool {
        let kept = Set(deferredCompletions.map(\.id))
        return saveDeferredCompletions(completions.filter { completion in
            guard let id = completion.householdId, !saved.contains(id) else { return false }
            return kept.contains(completion.id)
                || (deferred.contains(id) && !loadedGlobalCompletionIDs.contains(completion.id))
        })
    }

    private func saveDeferredCompletions(_ completions: [TaskCompletion]) -> Bool {
        deferredCompletions = completions
        var state = loadDeviceState()
        guard !completions.isEmpty || state.deferredCompletions != nil else { return true }
        state.deferredCompletions = completions.isEmpty ? nil : completions
        // On failure, the next save tries again.
        if writeDeviceState(state) { return true }
        logger.error("Could not record completions waiting for a download")
        return false
    }

    // MARK: - Supply Stock (legacy flat — migration only)

    func loadSupplyStockLegacy() -> [String: SupplyStock]? {
        loadValid([String: SupplyStock].self, local: supplyStockURL, cloud: cloudURL(for: "supply_stock.json"))?.value
    }

    // MARK: - Supply Stock (per-household scoped)

    private static let supplyStockFilename = "supply_stock.json"

    func hasPrivateSupplyStockMirror(for householdId: UUID) -> Bool {
        guard let root = iCloudURL else { return true }
        let privateName = Self.cloudFilename(Self.supplyStockFilename, mirror: .privateOnly)
        let entry = cloudEntry(privateName, in: Self.householdDir(householdId, in: root))
        return entry.file || entry.placeholder
    }

    func loadSupplyStock(
        for householdId: UUID,
        mirror: TaskMirror,
        sharedSupplies: Set<String> = []
    ) -> [String: SupplyStock] {
        let file = householdFile(Self.supplyStockFilename, householdId: householdId, mirror: mirror)
        let source = supplyStockSource(householdId, mirror: mirror)
        let isPrivate: (String) -> Bool = { mirror == .all || !sharedSupplies.contains($0) }
        let held = loadHeld(
            [file], sources: [source],
            read: { read([String: SupplyStock].self, at: $0[0])?.value },
            join: { hold, mine, cloud in
                var mine = mine ?? [:]
                let original = base([String: SupplyStock].self, of: hold) ?? [:]
                if source.path != file.path {
                    mine.merge(cloud.filter { !isPrivate($0.key) }) { kept, _ in kept }
                }
                return mine.filter { !isPrivate($0.key) }.merging(UnreadCloudMerge.supplyStock(
                    base: .init(value: original.filter { isPrivate($0.key) }, wasSynced: hold.baseWasSynced),
                    mine: mine.filter { isPrivate($0.key) },
                    cloud: cloud.filter { isPrivate($0.key) }
                )) { $1 }
            },
            writes: { [try supplyStockWrite($0, to: file, mirror: mirror, sharedSupplies: sharedSupplies)] }
        )
        if let held { return held ?? [:] }
        guard mirror == .privateOnly else {
            return loadSynced([String: SupplyStock].self, file)?.value ?? [:]
        }
        let localStock = read([String: SupplyStock].self, at: file.local)?.value ?? [:]
        let newest = loadSynced([String: SupplyStock].self, source)?.value ?? localStock
        // Upgrade path: a shared supply missing locally is taken from the
        // legacy copy; the private one holds none.
        let legacyOnlyShared = source.path == file.path ? [:] : newest.filter {
            sharedSupplies.contains($0.key) && localStock[$0.key] == nil
        }
        return legacyOnlyShared
            .merging(localStock.filter { sharedSupplies.contains($0.key) }) { $1 }
            .merging(newest.filter { !sharedSupplies.contains($0.key) }) { $1 }
    }

    /// The iCloud file a household's supply levels load from. Before any
    /// `.privateOnly` save writes `private_supply_stock.json`, that is the
    /// legacy `supply_stock.json`.
    private func supplyStockSource(_ householdId: UUID, mirror: TaskMirror) -> SyncedFile {
        let usesLegacy = mirror == .privateOnly && !hasPrivateSupplyStockMirror(for: householdId)
        return householdFile(Self.supplyStockFilename, householdId: householdId, mirror: usesLegacy ? .all : mirror)
    }

    private func supplyStockWrite(
        _ stock: [String: SupplyStock], to file: SyncedFile, mirror: TaskMirror, sharedSupplies: Set<String>
    ) throws -> FileWrite {
        let local = try encoder.encode(stock)
        let cloud = mirror == .all ? local : try encoder.encode(stock.filter { !sharedSupplies.contains($0.key) })
        return (file, local, cloud)
    }

    /// Local only: see `CloudSyncState`.
    func loadCloudSyncState(for householdId: UUID) -> CloudSyncState {
        guard let data = try? Data(contentsOf: scopedLocal("cloud_state.json", householdId: householdId)) else { return CloudSyncState() }
        return (try? decoder.decode(CloudSyncState.self, from: data)) ?? CloudSyncState()
    }

    func saveCloudSyncState(_ state: CloudSyncState, for householdId: UUID) {
        guard let data = try? encoder.encode(state) else { return }
        _ = try? writeLocal(data, to: scopedLocal("cloud_state.json", householdId: householdId))
    }

    private func writeSupplyStock(
        _ stock: [String: SupplyStock],
        for householdId: UUID,
        mirror: TaskMirror,
        sharedSupplies: Set<String>,
        forceMirrorUpdate: Bool = false,
        replacing: Bool = false
    ) throws {
        let file = householdFile(Self.supplyStockFilename, householdId: householdId, mirror: mirror)
        try writeFiles(
            [supplyStockWrite(stock, to: file, mirror: mirror, sharedSupplies: sharedSupplies)],
            sources: [supplyStockSource(householdId, mirror: mirror)], mirror: mirror,
            forceCloudMirror: forceMirrorUpdate, replacing: replacing
        ) {
            guard let previous = read([String: SupplyStock].self, at: file.local)?.value else {
                return false
            }
            let isPersonal: (String, SupplyStock) -> Bool = { name, _ in !sharedSupplies.contains(name) }
            return previous.filter(isPersonal) == stock.filter(isPersonal)
        }
    }

    @discardableResult
    func saveSupplyStock(
        _ stock: [String: SupplyStock],
        for householdId: UUID,
        mirror: TaskMirror,
        sharedSupplies: Set<String> = [],
        forceMirrorUpdate: Bool = false,
        replacing: Bool = false
    ) -> Bool {
        do {
            try writeSupplyStock(
                stock,
                for: householdId,
                mirror: mirror,
                sharedSupplies: sharedSupplies,
                forceMirrorUpdate: forceMirrorUpdate,
                replacing: replacing
            )
            return true
        } catch {
            logger.error("Could not save supply stock for household \(householdId.uuidString, privacy: .public): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Household Index

    /// Per-device state. Each device keeps its own active household, so
    /// switching homes on a phone doesn't switch the Mac too.
    private struct DeviceState: Codable {
        var activeHouseholdId: UUID?
        var pendingRemovedProfileIDs: Set<UUID>?
        /// Profiles that stood in for the user's own while it was downloading,
        /// by the id that replaced them.
        var replacedProfileIDs: [UUID: UUID]?
        /// Completions their household's own history file doesn't hold yet,
        /// because it was downloading when they were added.
        var deferredCompletions: [TaskCompletion]?
    }

    private func loadDeviceState() -> DeviceState {
        guard let data = try? Data(contentsOf: deviceStateURL),
              let state = try? decoder.decode(DeviceState.self, from: data) else {
            return DeviceState()
        }
        return state
    }

    @discardableResult
    private func writeDeviceState(_ state: DeviceState) -> Bool {
        guard let data = try? encoder.encode(state) else { return false }
        return (try? writeLocal(data, to: deviceStateURL)) != nil
    }

    func loadPendingRemovedProfileIDs() -> Set<UUID> {
        loadDeviceState().pendingRemovedProfileIDs ?? []
    }

    @discardableResult
    func savePendingRemovedProfileIDs(_ ids: Set<UUID>) -> Bool {
        var state = loadDeviceState()
        state.pendingRemovedProfileIDs = ids.isEmpty ? nil : ids
        return writeDeviceState(state)
    }

    /// The synced index with this device's own active household applied.
    /// Falls back to the synced value on first run after updating, or when
    /// the household this device had open was removed elsewhere.
    func loadHouseholdIndex() -> HouseholdIndex? {
        guard var index = loadSyncedHouseholdIndex() else { return nil }
        if let localID = loadDeviceState().activeHouseholdId,
           index.households.contains(where: { $0.id == localID }) {
            index.activeHouseholdId = localID
        }
        return index
    }

    private var lastSavedActiveHouseholdId: UUID?

    private func saveDeviceState(activeHouseholdId: UUID) {
        guard activeHouseholdId != lastSavedActiveHouseholdId else { return }
        lastSavedActiveHouseholdId = activeHouseholdId
        var state = loadDeviceState()
        state.activeHouseholdId = activeHouseholdId
        writeDeviceState(state)
    }

    private func loadSyncedHouseholdIndex() -> HouseholdIndex? {
        let validate: (HouseholdIndex) -> Bool = { index in
            index.activeHousehold != nil
                && Set(index.households.map(\.id)).count == index.households.count
                && index.households.allSatisfy { Set($0.members.map(\.id)).count == $0.members.count }
        }
        let file = globalFile(Self.indexFilename)
        if isAwaitingCloudReconciliation,
           let cloud = file.cloud,
           let remote = loadValid(HouseholdIndex.self, local: cloud, cloud: nil, validate: validate) {
            if adoptRemoteIndexOverBootstrap() { return remote.value }
            return read(HouseholdIndex.self, at: file.local, validate: validate)?.value ?? remote.value
        }
        // While the bootstrap waits, its own rules keep it off iCloud.
        let held = isAwaitingCloudReconciliation ? nil : loadHeld(
            [file],
            read: { read(HouseholdIndex.self, at: $0[0], validate: validate)?.value },
            join: { hold, mine, cloud in
                mine.map {
                    UnreadCloudMerge.index(
                        base: .init(value: base(HouseholdIndex.self, of: hold), wasSynced: hold.baseWasSynced), mine: $0, cloud: cloud
                    )
                } ?? cloud
            },
            writes: { [fullWrite(try encoder.encode($0), to: file)] }
        )
        return held ?? loadSynced(HouseholdIndex.self, file, validate: validate)?.value
    }

    #if DEBUG
    private var failNextHouseholdIndexSave = false
    private(set) var householdIndexSaveAttempts = 0

    func setFailNextHouseholdIndexSave(_ fail: Bool) {
        failNextHouseholdIndexSave = fail
    }
    #endif

    @discardableResult
    func saveHouseholdIndex(_ index: HouseholdIndex) -> Bool {
        #if DEBUG
        householdIndexSaveAttempts += 1
        if failNextHouseholdIndexSave {
            failNextHouseholdIndexSave = false
            return false
        }
        #endif
        saveDeviceState(activeHouseholdId: index.activeHouseholdId)
        guard let data = try? encoder.encode(index) else { return false }
        return saveGlobal(data, Self.indexFilename)
    }

    /// A pending index can be replaced wholesale by the downloaded one.
    /// Check before accepting an invitation and again at the commit boundary.
    /// Joining as a stand-in profile would leave it in the other household.
    func requireReconciledIndexForInvitation() throws {
        if isAwaitingCloudReconciliation || isMissing([globalFile(Self.profileFilename)]) {
            throw IncomingHouseholdShareError.awaitingHouseholdIndex
        }
    }

    /// Invitation registration must persist its index before publishing a new
    /// active home; otherwise a relaunch can lose an apparently successful join.
    func saveHouseholdIndexReliably(_ index: HouseholdIndex) throws {
        try requireReconciledIndexForInvitation()
        try writeGlobal(encoder.encode(index), Self.indexFilename)
        saveDeviceState(activeHouseholdId: index.activeHouseholdId)
    }

    /// Erases a removed household's folders, here and in iCloud, and its
    /// history in the kept copies. Returns false if something is left, such
    /// as iCloud's folder while iCloud is stalled.
    @discardableResult
    func deleteHouseholdDirectory(_ householdId: UUID) -> Bool {
        writtenCompletions[householdId] = nil
        var folders = [Self.householdDir(householdId, in: documentsURL)]
        var reachesICloud = !isICloudStalled
        if let cloud = iCloudURL.map({ Self.householdDir(householdId, in: $0) }) {
            if answering(cloud) { folders.append(cloud) } else { reachesICloud = false }
        }
        for folder in folders { try? fileManager.removeItem(at: folder) }
        try? fileManager.removeItem(at: Self.householdDir(householdId, in: holdsURL))
        let foldersErased = !folders.contains { fileManager.fileExists(atPath: $0.path) }
        let waitingErased = saveDeferredCompletions(deferredCompletions.filter { $0.householdId != householdId })
        let copiesErased = eraseFromKeptCompletions(householdId) && waitingErased
        let erased = reachesICloud && foldersErased && copiesErased
        if erased {
            logger.info("Deleted household directory \(householdId.uuidString, privacy: .public)")
        } else {
            logger.error("Could not fully delete household \(householdId.uuidString, privacy: .public)")
        }
        return erased
    }

    /// The copies kept beside the global history (`.pre-split`, `.bootstrap-`)
    /// are never loaded or saved again, so a removed household is taken out of
    /// them here. An unreadable `.recovery-` copy stays until a reset.
    private func eraseFromKeptCompletions(_ householdId: UUID) -> Bool {
        var erased = true
        let names = (try? fileManager.contentsOfDirectory(atPath: documentsURL.path)) ?? []
        for name in names where name.hasPrefix(Self.completionsFilename + ".") {
            let url = documentsURL.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let saved = try? decoder.decode([TaskCompletion].self, from: data) else { continue }
            let remaining = saved.filter { $0.householdId != householdId }
            guard remaining.count < saved.count else { continue }
            do {
                try compactEncoder.encode(remaining).write(to: url, options: .atomic)
            } catch {
                logger.error("Could not erase a removed household from \(name, privacy: .public): \(error.localizedDescription)")
                erased = false
            }
        }
        return erased
    }

    /// Deletes the flat files migration copied into the household it created.
    /// Only migration reads them.
    func deleteMigratedFlatFiles() {
        for file in [tasksURL, supplyStockURL, householdURL] {
            try? fileManager.removeItem(at: file)
            if let cloud = cloudURL(for: file.lastPathComponent) { try? fileManager.removeItem(at: cloud) }
        }
    }

    // MARK: - Legacy household profiles file (migration only)

    func loadLegacyHouseholdProfiles() -> [UserProfile]? {
        loadValid([UserProfile].self, local: householdURL, cloud: cloudURL(for: "household.json"))?.value
    }

    // MARK: - Export/Import

    struct AppBackup: Codable {
        static let currentVersion = 1
        let version: Int
        let exported: String
        let tasks: [HouseholdTask]
        let profile: UserProfile
        let completions: [TaskCompletion]
        let householdId: UUID?
        let supplyStock: [String: SupplyStock]?
        /// The open home's name; nil for a joined home, which isn't restored.
        let householdName: String?
        let otherHouseholds: [HouseholdBackup]?

        init(
            version: Int,
            exported: String,
            tasks: [HouseholdTask],
            profile: UserProfile,
            completions: [TaskCompletion],
            householdId: UUID? = nil,
            supplyStock: [String: SupplyStock]? = nil,
            householdName: String? = nil,
            otherHouseholds: [HouseholdBackup]? = nil
        ) {
            self.version = version
            self.exported = exported
            self.tasks = tasks
            self.profile = profile
            self.completions = completions
            self.householdId = householdId
            self.supplyStock = supplyStock
            self.householdName = householdName
            self.otherHouseholds = otherHouseholds
        }

        var exportedAt: Date? { ISO8601DateFormatter().date(from: exported) }

        /// Task ids are unique within a home only: importing one home's
        /// backup into another leaves both with the same ids.
        var isValid: Bool {
            let others = otherHouseholds ?? []
            let homeIDs = others.map(\.id) + (householdId.map { [$0] } ?? [])
            return version == Self.currentVersion && Set(homeIDs).count == homeIDs.count
                && ([tasks] + others.map(\.tasks)).allSatisfy { Set($0.map(\.id)).count == $0.count }
                && TaskStore.uniqueIDs(completions)
        }

        func sanitized() -> AppBackup {
            AppBackup(
                version: version,
                exported: exported,
                tasks: tasks.map { $0.sanitized() },
                profile: profile.sanitized(),
                completions: completions.map { $0.sanitized() },
                householdId: householdId,
                supplyStock: supplyStock,
                householdName: householdName,
                otherHouseholds: otherHouseholds?.map { $0.sanitized() }
            )
        }
    }

    /// Moves a backup's completions to `destinationHouseholdId` when their
    /// source household isn't in `knownHouseholdIds` (e.g. restoring on a new
    /// device or after a reset). Every other completion stays attached to its
    /// original household so restoring on the original device never moves
    /// another household's history.
    nonisolated static func rescopingCompletions(
        from backup: AppBackup,
        destinationHouseholdId: UUID,
        knownHouseholdIds: Set<UUID>
    ) -> [TaskCompletion] {
        if let sourceHouseholdId = backup.householdId {
            guard !knownHouseholdIds.contains(sourceHouseholdId),
                  sourceHouseholdId != destinationHouseholdId else {
                return backup.completions
            }
            return backup.completions.map { completion in
                guard completion.householdId == sourceHouseholdId else { return completion }
                var rescoped = completion
                rescoped.householdId = destinationHouseholdId
                return rescoped
            }
        }
        let backupTaskIds = Set(backup.tasks.map(\.id))
        let matchedSourceIds = Set(
            backup.completions.compactMap { completion -> UUID? in
                guard backupTaskIds.contains(completion.taskId) else { return nil }
                return completion.householdId
            }
        )
        // Only rescope non-nil legacy completions when all matching completions
        // identify a single source household and that household isn't on this
        // device. If multiple households (known or unknown) share a task ID,
        // preserve their original household IDs rather than mixing histories.
        let unambiguousSourceId: UUID? = {
            guard matchedSourceIds.count == 1,
                  let onlyId = matchedSourceIds.first,
                  !knownHouseholdIds.contains(onlyId) else { return nil }
            return onlyId
        }()
        return backup.completions.map { completion in
            guard backupTaskIds.contains(completion.taskId) else { return completion }
            let shouldRescope: Bool
            if let existingId = completion.householdId {
                shouldRescope = existingId == unambiguousSourceId
            } else {
                shouldRescope = true
            }
            guard shouldRescope else { return completion }
            var rescoped = completion
            rescoped.householdId = destinationHouseholdId
            return rescoped
        }
    }

    private var isExporting = false
    /// The replacement an export sees before a load has recorded it.
    private var exportedProfileIDs: [UUID: UUID]?

    /// The open home plus every other home of `households` this user owns.
    /// Nil if one of them can't be read in full on this device, or iCloud
    /// hasn't said which homes there are, rather than a backup that silently
    /// leaves chores out.
    func exportBackup(householdId: UUID, mirrors: [UUID: TaskMirror], households: [Household] = []) -> Data? {
        // Nothing read here reaches the open workspace, so it still has to
        // load any newer iCloud copy.
        let known = (knownDates, failedReads, unreadPaths, absentPaths, syncedData)
        isExporting = true
        defer {
            (knownDates, failedReads, unreadPaths, absentPaths, syncedData) = known
            isExporting = false
            exportedProfileIDs = nil
        }
        let owned = households.filter(\.ownerIsCurrentUser)
        let others = owned.filter { $0.id != householdId }
        // Checks every home, so that each pending download gets started.
        let pending = ([householdId] + others.map(\.id)).filter {
            isAwaitingDownload($0, mirror: mirrors[$0] ?? .all, isOpen: $0 == householdId)
        }
        guard !isAwaitingCloudReconciliation, pending.isEmpty, !isHistoryIncomplete(mirrors: mirrors) else { return nil }
        // First: a stand-in replaced by the user's own profile hands over its
        // chores as they are read below.
        let profileFile = globalFile(Self.profileFilename)
        let standIn = hold(on: profileFile.path)?.hadNoCopy == true
            ? read(UserProfile.self, at: profileFile.local)?.value.id : nil
        let profile = loadProfile()
        if let standIn, standIn != profile.id {
            exportedProfileIDs = (loadDeviceState().replacedProfileIDs ?? [:]).merging([standIn: profile.id]) { $1 }
        }
        guard let open = backupRecords(of: householdId, mirror: mirrors[householdId] ?? .all) else { return nil }
        var otherHouseholds: [HouseholdBackup] = []
        for home in others {
            guard let records = backupRecords(of: home.id, mirror: mirrors[home.id] ?? .all) else { return nil }
            otherHouseholds.append(HouseholdBackup(
                id: home.id, name: home.name, tasks: records.tasks, supplyStock: records.supplyStock
            ))
        }
        let backup = AppBackup(
            version: AppBackup.currentVersion,
            exported: ISO8601DateFormatter().string(from: Date()),
            tasks: open.tasks,
            profile: profile,
            completions: loadCompletions(mirrors: mirrors),
            householdId: householdId,
            supplyStock: open.supplyStock,
            householdName: owned.first { $0.id == householdId }?.name,
            otherHouseholds: otherHouseholds
        )
        return try? encoder.encode(backup)
    }

    /// Nil when a saved file is damaged and nothing can stand in for it.
    private func backupRecords(
        of householdId: UUID, mirror: TaskMirror
    ) -> (tasks: [HouseholdTask], supplyStock: [String: SupplyStock])? {
        let tasksFile = householdFile("tasks.json", householdId: householdId, mirror: mirror)
        let stockFile = householdFile(Self.supplyStockFilename, householdId: householdId, mirror: mirror)
        guard !isDamaged([HouseholdTask].self, tasksFile, mirror: mirror, validate: Self.uniqueIDs),
              !isDamaged([String: SupplyStock].self, stockFile, mirror: mirror) else { return nil }
        let tasks = loadTasks(for: householdId, mirror: mirror)
        let stock = loadSupplyStock(
            for: householdId, mirror: mirror, sharedSupplies: DataStore.sharedSupplyNames(in: tasks)
        )
        return (tasks, stock)
    }

    /// Whether `file` is saved but no copy of it can be used. A shared home's
    /// records come from the local copy alone, so only that one counts.
    private func isDamaged<Value: Decodable>(
        _ type: Value.Type, _ file: SyncedFile, mirror: TaskMirror, validate: (Value) -> Bool = { _ in true }
    ) -> Bool {
        let cloud = mirror == .all ? file.cloud : nil
        return [file.local, cloud].contains { $0.map { fileManager.fileExists(atPath: $0.path) } ?? false }
            && loadValid(type, local: file.local, cloud: cloud, validate: validate) == nil
    }

    /// Whether `loadCompletions` would leave out history that is still
    /// downloading or damaged. A restore replaces every home's.
    private func isHistoryIncomplete(mirrors: [UUID: TaskMirror]) -> Bool {
        let files = [(globalFile(Self.completionsFilename), TaskMirror.all)] + mirrors.map { id, mirror in
            (householdFile(Self.completionsFilename, householdId: id, mirror: mirror), mirror)
        }
        // Every one is checked, so that all downloads start.
        return !files.filter { file, mirror in
            file.cloud.map(isUndownloaded) ?? false
                || isDamaged([TaskCompletion].self, file, mirror: mirror, validate: Self.uniqueIDs)
        }.isEmpty
    }

    /// Whether some of a home's records haven't reached this device. A home
    /// that isn't open may have no local copy at all, and a shared one's
    /// chores arrive only by CloudKit once it has been opened.
    private func isAwaitingDownload(_ householdId: UUID, mirror: TaskMirror, isOpen: Bool) -> Bool {
        let names = [Self.completionsFilename] + Self.openHouseholdFilenames
        let undownloaded = householdCloudFiles(names, householdId: householdId, mirror: mirror)
            .filter { isUndownloaded($0.url) }
        guard undownloaded.isEmpty else { return true }
        guard !fileManager.fileExists(atPath: scopedLocal("tasks.json", householdId: householdId).path) else { return false }
        if mirror == .privateOnly || isICloudStalled { return true }
        guard !isOpen, configuredICloudURL != nil else { return false }
        return scopedCloud("tasks.json", householdId: householdId)
            .map { !fileManager.fileExists(atPath: $0.path) } ?? true
    }

    /// Decodes, validates, and sanitizes a backup without touching storage.
    /// Returns `nil` for unreadable, unsupported, or duplicate-ID backups.
    nonisolated static func decodeBackup(_ data: Data) -> AppBackup? {
        guard let backup = try? makeDecoder().decode(AppBackup.self, from: data), backup.isValid else { return nil }
        return backup.sanitized()
    }

    /// A provider may need to download the file. Keep that wait off both
    /// the UI actor and the actor serving ordinary saves.
    @concurrent
    nonisolated static func readBackup(from url: URL) async throws -> AppBackup? {
        try Task.checkCancellation()
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        try Task.checkCancellation()
        return decodeBackup(data)
    }

    func importBackup(from data: Data, householdId: UUID, mirrors: [UUID: TaskMirror]) -> Bool {
        guard let backup = Self.decodeBackup(data) else { return false }
        return (try? importBackup(backup, householdId: householdId, mirrors: mirrors)) != nil
    }

    /// `homes` are written under their new ids; the caller lists them in the
    /// household index once this succeeds. Without a plan, a backup holding
    /// other homes is refused rather than restored without them.
    func importBackup(
        _ backup: AppBackup, householdId: UUID, mirrors: [UUID: TaskMirror], homes: BackupHomePlan? = nil
    ) throws {
        guard backup.isValid, homes != nil || backup.otherHouseholds?.isEmpty ?? true else {
            throw BackupImportError.invalidFile
        }
        // The synced index would replace the household imported into.
        guard !isAwaitingCloudReconciliation else { throw BackupImportError.awaitingHouseholds }
        let homes = homes ?? BackupHomePlan()
        let knownHouseholdIds = Set(mirrors.keys)
        let mirrors = mirrors.merging(homes.added.map { ($0.id, TaskMirror.all) }) { current, _ in current }
        // Ordinary saves defer pending history to the global file, but the
        // downloaded file would later take precedence over a restore.
        guard !mirrors.contains(where: { isDownloadingCompletions($0.key, mirror: $0.value) }) else {
            throw BackupImportError.downloadingHistory
        }
        let sanitized = backup.sanitized()
        let rescopedCompletions = Self.rescopingCompletions(
            from: sanitized,
            destinationHouseholdId: householdId,
            knownHouseholdIds: knownHouseholdIds
        ).map { completion in
            guard let id = completion.householdId.flatMap({ homes.completionHomeIDs[$0] }) else { return completion }
            var moved = completion
            moved.householdId = id
            return moved
        }
        let destinationMirror = mirrors[householdId] ?? .all
        let destinationSharedSupplies = DataStore.sharedSupplyNames(in: sanitized.tasks)
        do {
            // Unlisted homes come first: failing here replaces nothing.
            for home in homes.added {
                try saveWorkspaceReliably(
                    tasks: home.tasks.map { $0.sanitized() }, supplyStock: home.supplyStock,
                    for: home.id, mirror: .all
                )
            }
            try writeTaskFiles(sanitized.tasks, for: householdId, mirror: destinationMirror, replacing: true)
        } catch {
            logger.error("Could not restore tasks: \(error.localizedDescription)")
            throw BackupImportError.saveFailed
        }
        guard saveProfile(sanitized.profile, replacing: true),
              saveCompletions(rescopedCompletions, mirrors: mirrors, restoring: true),
              sanitized.supplyStock.map({
                  saveSupplyStock(
                      $0,
                      for: householdId,
                      mirror: destinationMirror,
                      sharedSupplies: destinationSharedSupplies,
                      forceMirrorUpdate: true,
                      replacing: true
                  )
              }) ?? true else {
            throw BackupImportError.saveFailed
        }
        logger.info("Imported backup with \(sanitized.tasks.count) tasks into household \(householdId.uuidString, privacy: .public)")
    }

    // MARK: - Reset

    @discardableResult
    func resetAllData() -> Bool {
        let localCleared = removeAllItems(in: documentsURL)
        let cloudCleared = iCloudURL.map { removeAllItems(in: $0) } ?? (configuredICloudURL == nil)
        unreadableFiles.removeAll()
        absentPaths = []
        knownDates = [:]
        failedReads = []
        unreadPaths = []
        syncedData = [:]
        writtenCompletions = [:]
        loadedGlobalCompletionIDs = []
        deferredCompletions = []
        lastSavedActiveHouseholdId = nil
        reconciliationMarkerExists = false
        let allCleared = localCleared && cloudCleared
        if allCleared {
            logger.info("All data reset")
        } else {
            logger.error("Reset completed with remaining items (localCleared=\(localCleared), cloudCleared=\(cloudCleared))")
        }
        return allCleared
    }

    private func removeAllItems(in directory: URL) -> Bool {
        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return true
        } catch {
            logger.error("Could not list directory during reset (\(directory.lastPathComponent, privacy: .public)): \(error.localizedDescription)")
            return false
        }
        var succeeded = true
        for entry in entries {
            do {
                try fileManager.removeItem(at: entry)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                continue
            } catch {
                logger.error("Could not remove \(entry.lastPathComponent, privacy: .public) during reset: \(error.localizedDescription)")
                succeeded = false
            }
        }
        return succeeded
    }
}
