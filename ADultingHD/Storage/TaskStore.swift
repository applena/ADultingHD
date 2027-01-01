import Foundation
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "TaskStore")

enum BackupImportError: LocalizedError {
    case invalidFile, staleHousehold, downloadingHistory, awaitingHouseholdIndex, saveFailed

    var errorDescription: String? {
        switch self {
        case .invalidFile: "That backup is invalid or unsupported. Nothing was changed."
        case .staleHousehold: "The household changed. Nothing was imported. Select the intended household and try again."
        case .downloadingHistory: "iCloud is downloading completion history. Nothing was imported. Try again when it finishes."
        case .awaitingHouseholdIndex: "iCloud is still checking for your households. Nothing was imported. Try again when they finish loading."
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
    private var profileURL: URL { documentsURL.appendingPathComponent("profile.json") }
    private var completionsURL: URL { documentsURL.appendingPathComponent("completions.json") }
    private var supplyStockURL: URL { documentsURL.appendingPathComponent("supply_stock.json") }
    private var householdURL: URL { documentsURL.appendingPathComponent("household.json") }
    private var householdIndexURL: URL { documentsURL.appendingPathComponent(Self.indexFilename) }
    /// Device-only choices (never mirrored to iCloud), such as which
    /// household this device has open.
    private var deviceStateURL: URL { documentsURL.appendingPathComponent("device_state.json") }

    /// `<root>/households/<id>/`, under Documents or the iCloud container.
    private static func householdDir(_ householdId: UUID, in root: URL) -> URL {
        root.appendingPathComponent("households", isDirectory: true)
            .appendingPathComponent(householdId.uuidString, isDirectory: true)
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
        var recovered = false
        for (url, _) in candidates {
            do {
                let data = try Data(contentsOf: url)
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

    private func modificationDate(of url: URL) -> Date {
        // A URL caches what it read, which a write since has made stale.
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private enum StorageError: LocalizedError {
        case invalidData
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .invalidData: "Saved data contains invalid or duplicate identifiers."
            case .verificationFailed: "The household could not be saved. Please try again."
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

    private func mirrorToCloud(_ data: Data, at cloud: URL?) {
        guard let cloud else { return }
        do {
            if try writeLocal(data, to: cloud), usesSystemICloud {
                Task { @MainActor in ICloudMonitor.shared.markLocalWrite() }
            }
        } catch {
            logger.error("Could not mirror \(cloud.lastPathComponent, privacy: .public) to iCloud: \(error.localizedDescription)")
        }
    }

    /// Mirrors after a local write. A save that changed nothing locally
    /// leaves a newer iCloud copy alone: another device wrote it and this
    /// one hasn't loaded it yet, so mirroring would replace that device's
    /// changes with stale ones.
    private func mirrorToCloud(_ data: Data, at cloud: URL?, after local: URL, changed: Bool) {
        if let cloud, !changed, modificationDate(of: cloud) > modificationDate(of: local) { return }
        mirrorToCloud(data, at: cloud)
    }

    /// Writes `data` locally and to iCloud.
    @discardableResult
    private func dualWriteAt(_ data: Data, local: URL, cloud: URL?) -> Bool {
        do {
            let changed = try writeLocal(data, to: local)
            mirrorToCloud(data, at: cloud, after: local, changed: changed)
            return true
        } catch {
            logger.error("Could not save \(local.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            return false
        }
    }

    /// Convenience overload for flat (non-scoped) files: the household
    /// index, profile, and completions. These are shared by every household,
    /// so while a fresh-install bootstrap is unreconciled with iCloud they
    /// stay local-only and cannot replace the user's synced copies.
    @discardableResult
    private func dualWrite(_ data: Data, local: URL, filename: String) -> Bool {
        dualWriteAt(data, local: local, cloud: isAwaitingCloudReconciliation ? nil : cloudURL(for: filename))
    }

    // MARK: - Changes from another device

    /// What a load reads only for the open household.
    private static let openHouseholdFilenames = ["tasks.json", "task_planning.json", supplyStockFilename]

    /// The iCloud files a workspace load reads, whether or not they exist:
    /// the shared ones, every household's history, and the active
    /// household's tasks and supplies. Empty while iCloud is stalled.
    private func workspaceCloudFiles(active: UUID, mirrors: [UUID: TaskMirror]) -> [URL] {
        Self.globalFilenames.compactMap { cloudURL(for: $0) }
            + mirrors.flatMap { householdCloudFiles([Self.completionsFilename], householdId: $0.key, mirror: $0.value) }
            + householdCloudFiles(Self.openHouseholdFilenames, householdId: active, mirror: mirrors[active] ?? .all)
    }

    private func householdCloudFiles(_ names: [String], householdId: UUID, mirror: TaskMirror) -> [URL] {
        names.compactMap { scopedCloud(Self.cloudFilename($0, mirror: mirror), householdId: householdId) }
    }

    /// Counts a household's iCloud files under `mirror` as known where this
    /// device never read or wrote them, without loading them.
    func disregardUnreadCloudFiles(of householdId: UUID, mirror: TaskMirror) {
        let names = [Self.completionsFilename] + Self.openHouseholdFilenames
        for url in householdCloudFiles(names, householdId: householdId, mirror: mirror)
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
        for url in files where fileManager.fileExists(atPath: url.path) {
            let date = modificationDate(of: url)
            if date != knownDates[url] { changed[url] = date }
        }
        guard !changed.isEmpty else { return false }
        // A reload takes every file again, so one loaded before that can't be
        // read now would come back stale or empty. Keep what is in memory,
        // ask again at the next change, and let a save that replaces an
        // unread copy keep it as a recovery file.
        let lost = files.filter { knownDates[$0] != nil && !canReload($0, changed: changed[$0] != nil) }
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
            return !isUndownloaded(url.lastPathComponent, in: url.deletingLastPathComponent())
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
    private static let globalFilenames = [indexFilename, "profile.json", "completions.json"]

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
            fileManager.fileExists(atPath: iCloudURL.appendingPathComponent(".\(name).icloud").path)
        )
    }

    /// Whether iCloud holds `name` in `folder` without a readable copy yet (a
    /// placeholder, or a download still in progress). Starts the download.
    private func isUndownloaded(_ name: String, in folder: URL) -> Bool {
        let entry = cloudEntry(name, in: folder)
        let url = folder.appendingPathComponent(name)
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
        return isUndownloaded(Self.indexFilename, in: iCloudURL)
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
        clearReconciliationMarker()
        for name in Self.globalFilenames {
            let local = documentsURL.appendingPathComponent(name)
            if let data = try? Data(contentsOf: local) { mirrorToCloud(data, at: cloudURL(for: name)) }
        }
        logger.info("☁️ No remote household index; mirrored the local bootstrap to iCloud")
    }

    /// A remote index wins over an unmirrored bootstrap regardless of file
    /// dates. The bootstrap's shared files are kept as recovery copies so the
    /// remote profile and completions load instead.
    private func adoptRemoteIndexOverBootstrap() {
        clearReconciliationMarker()
        for name in Self.globalFilenames {
            let local = documentsURL.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: local.path),
                  let cloud = cloudURL(for: name), fileManager.fileExists(atPath: cloud.path) else { continue }
            try? fileManager.moveItem(at: local, to: local.appendingPathExtension("bootstrap-\(UUID().uuidString)"))
        }
        logger.info("☁️ Adopted the synced household index over a fresh-install bootstrap")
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
                  validate: { Set($0.map(\.id)).count == $0.count })?.value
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
        let privateIDs = Set(privateRecords.map(\.id))
        return (local ?? []).filter { !isPrivate($0) && !privateIDs.contains($0.id) } + privateRecords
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

    /// Writes one household's `files` locally and their `mirror` share to
    /// iCloud (under `cloudFilename`). A `.privateOnly` save whose private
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
    /// local bytes.
    private func writeHouseholdFiles(
        _ files: [(name: String, local: Data, cloud: Data)],
        householdId: UUID, mirror: TaskMirror, forceCloudMirror: Bool = false, samePrivate: () -> Bool
    ) throws {
        let urls = files.map {
            (local: scopedLocal($0.name, householdId: householdId),
             cloud: scopedCloud(Self.cloudFilename($0.name, mirror: mirror), householdId: householdId))
        }
        let defersToCloud = !forceCloudMirror && mirror == .privateOnly && urls.first.map { first in
            first.cloud.map { modificationDate(of: $0) > modificationDate(of: first.local) } ?? false
        } == true && samePrivate()
        for (file, url) in zip(files, urls) {
            if defersToCloud {
                let date = modificationDate(of: url.local)
                if try writeLocal(file.local, to: url.local) {
                    try fileManager.setAttributes([.modificationDate: date], ofItemAtPath: url.local.path)
                }
            } else {
                let changed = try writeLocal(file.local, to: url.local)
                mirrorToCloud(file.cloud, at: url.cloud, after: url.local, changed: changed || forceCloudMirror)
            }
        }
    }

    func loadTasks(for householdId: UUID, mirror: TaskMirror) -> [HouseholdTask] {
        let local = localTaskFiles(householdId)
        let cloud = scopedCloud(Self.cloudFilename("tasks.json", mirror: mirror), householdId: householdId).map {
            (tasks: $0, planning: scopedCloud(Self.cloudFilename("task_planning.json", mirror: mirror),
                                              householdId: householdId) ?? $0)
        }
        let loaded = loadMirrored(mirror: mirror, isPrivate: mirror.carries) { includeCloud in
            loadTaskFiles(local, cloud: includeCloud ? cloud : nil).map { ($0.tasks, $0.url != local.tasks) }
        } ?? []
        logger.info("Loaded \(loaded.count) tasks for household \(householdId.uuidString, privacy: .public)")
        return loaded
    }

    /// The newest readable copy of `tasks.json`, with its planning sidecar
    /// restored, and where it was read from.
    private func loadTaskFiles(
        _ local: (tasks: URL, planning: URL), cloud: (tasks: URL, planning: URL)?
    ) -> (tasks: [HouseholdTask], url: URL)? {
        guard let loaded = loadValid([HouseholdTask].self, local: local.tasks, cloud: cloud?.tasks,
                                     validate: { Set($0.map(\.id)).count == $0.count }) else {
            return nil
        }
        let sourceFields = (try? decoder.decode([StoredTaskPlanningFields].self, from: loaded.data)) ?? []
        let metadata = loadValid([TaskPlanningMetadata].self, local: local.planning, cloud: cloud?.planning)?.value ?? []
        return (Self.restoringPlanningMetadata(loaded.value, sourceFields: sourceFields, metadata: metadata), loaded.url)
    }

    private func localTaskFiles(_ householdId: UUID) -> (tasks: URL, planning: URL) {
        (scopedLocal("tasks.json", householdId: householdId), scopedLocal("task_planning.json", householdId: householdId))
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

    /// Each task file's name, its local bytes, and its iCloud bytes.
    private func taskFileWrites(
        _ tasks: [HouseholdTask], mirror: TaskMirror
    ) throws -> [(name: String, local: Data, cloud: Data)] {
        let local = try encodedTaskFiles(tasks)
        let cloud = mirror == .all ? local : try encodedTaskFiles(tasks.filter(mirror.carries))
        return [("tasks.json", local.tasks, cloud.tasks), ("task_planning.json", local.planning, cloud.planning)]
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

    private func writeTaskFiles(_ tasks: [HouseholdTask], for householdId: UUID, mirror: TaskMirror) throws {
        try writeHouseholdFiles(taskFileWrites(tasks, mirror: mirror), householdId: householdId, mirror: mirror) {
            samePrivateRecords(tasks.filter(mirror.carries),
                               asIn: loadTaskFiles(localTaskFiles(householdId), cloud: nil)?.tasks.filter(mirror.carries))
        }
    }

    /// Joining/merging may only retire a source after every destination file
    /// is safely on disk. Cloud availability never determines local durability.
    func saveWorkspaceReliably(
        tasks: [HouseholdTask],
        supplyStock: [String: SupplyStock],
        for householdId: UUID,
        mirror: TaskMirror
    ) throws {
        try writeTaskFiles(tasks, for: householdId, mirror: mirror)
        try writeSupplyStock(
            supplyStock,
            for: householdId,
            mirror: mirror,
            sharedSupplies: DataStore.sharedSupplyNames(in: tasks)
        )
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
        let cloud = cloudURL(for: "profile.json")
        guard let loaded = loadValid(UserProfile.self, local: profileURL, cloud: cloud) else {
            var profile = UserProfile()
            profile.name = UserProfile.defaultPlayerName()
            // Missing data is a fresh install; unreadable data needs recovery.
            // Do not replace the latter with a newly generated identity.
            if !fileManager.fileExists(atPath: profileURL.path),
               cloud.map({ !fileManager.fileExists(atPath: $0.path) }) ?? true {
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
    func saveProfile(_ profile: UserProfile) -> Bool {
        guard let data = try? encoder.encode(profile) else { return false }
        return dualWrite(data, local: profileURL, filename: "profile.json")
    }

    // MARK: - Completions

    // Each household keeps its history in `households/<id>/completions.json`,
    // mirrored like its tasks (`TaskMirror`). The global `completions.json`
    // keeps only history that belongs to no listed household. Builds before
    // the split wrote everything there, so a household with no file of its
    // own yet still reads its history from the global file (keeping that file
    // once as `completions.json.pre-split`); its next save moves it.

    private static let completionsFilename = "completions.json"
    private static func uniqueIDs(_ completions: [TaskCompletion]) -> Bool { Set(completions.map(\.id)).count == completions.count }

    /// Bytes last written per household history file, so an unchanged
    /// household costs no disk read on save.
    private var writtenCompletions: [UUID: Data] = [:]

    private func loadHouseholdCompletions(_ householdId: UUID, mirror: TaskMirror) -> [TaskCompletion]? {
        let local = scopedLocal(Self.completionsFilename, householdId: householdId)
        let cloud = scopedCloud(Self.cloudFilename(Self.completionsFilename, mirror: mirror), householdId: householdId)
        return loadMirrored(mirror: mirror, isPrivate: mirror.carries, fromPrivateCopy: \.asPersonal) {
            loadValid([TaskCompletion].self, local: local, cloud: $0 ? cloud : nil, validate: Self.uniqueIDs)
                .map { ($0.value, $0.url != local) }
        }

    }

    /// A household whose history iCloud holds but has not downloaded yet.
    /// Its history stays in the global file until it can be read, so a save
    /// can't replace it with an empty list.
    private func isDownloadingCompletions(_ householdId: UUID, mirror: TaskMirror) -> Bool {
        guard let root = iCloudURL else { return false }
        return isUndownloaded(Self.cloudFilename(Self.completionsFilename, mirror: mirror),
                              in: Self.householdDir(householdId, in: root))
    }

    /// Every completion: each listed household's own file, plus the global
    /// file's history for households without one yet and for none.
    func loadCompletions(mirrors: [UUID: TaskMirror]) -> [TaskCompletion] {
        let global = loadValid([TaskCompletion].self, local: completionsURL,
                               cloud: cloudURL(for: Self.completionsFilename), validate: Self.uniqueIDs)?.value ?? []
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
        return loaded + fromGlobal
    }

    @discardableResult
    func saveCompletions(_ completions: [TaskCompletion], mirrors: [UUID: TaskMirror], restoring: Bool = false) -> Bool {
        let writable = mirrors.filter { !isDownloadingCompletions($0.key, mirror: $0.value) }
        var savedAll = writable.count == mirrors.count
        let byHousehold = Dictionary(grouping: completions.filter { $0.householdId.map { writable[$0] != nil } ?? false },
                                     by: { $0.householdId! })
        // The history grows without bound; skip pretty-printing it.
        for (householdId, mirror) in writable {
            let own = byHousehold[householdId] ?? []
            let local = scopedLocal(Self.completionsFilename, householdId: householdId)
            do {
                let data = try compactEncoder.encode(own)
                // A restore must verify even a cached file and explicitly
                // replace history that exists only in iCloud with an empty list.
                if !restoring {
                    guard writtenCompletions[householdId] != data else { continue }
                    if own.isEmpty, !fileManager.fileExists(atPath: local.path) { continue }
                }
                let cloud = mirror == .all ? data : try compactEncoder.encode(own.filter(mirror.carries))
                try writeHouseholdFiles([(Self.completionsFilename, data, cloud)], householdId: householdId, mirror: mirror) {
                    samePrivateRecords(own.filter(mirror.carries),
                                       asIn: loadValid([TaskCompletion].self, local: local, cloud: nil)?.value.filter(mirror.carries))
                }
                writtenCompletions[householdId] = data
            } catch {
                logger.error("Could not save completions for household \(householdId.uuidString, privacy: .public): \(error.localizedDescription)")
                savedAll = false
            }
        }
        let global = completions.filter { $0.householdId.map { writable[$0] == nil } ?? true }
        guard let data = try? compactEncoder.encode(global) else { return false }
        return dualWrite(data, local: completionsURL, filename: Self.completionsFilename) && savedAll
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
        let local = scopedLocal(Self.supplyStockFilename, householdId: householdId)
        let legacyCloud = scopedCloud(Self.supplyStockFilename, householdId: householdId)
        guard mirror == .privateOnly else {
            return loadValid([String: SupplyStock].self, local: local, cloud: legacyCloud)?.value ?? [:]
        }
        let privateName = Self.cloudFilename(Self.supplyStockFilename, mirror: .privateOnly)
        let privateCloud = scopedCloud(privateName, householdId: householdId)
        let localStock = loadValid([String: SupplyStock].self, local: local, cloud: nil)?.value ?? [:]
        let hasPrivateCloud = iCloudURL.map { root in
            let entry = cloudEntry(privateName, in: Self.householdDir(householdId, in: root))
            return entry.file || entry.placeholder
        } ?? false
        guard hasPrivateCloud else {
            // Upgrade path: before any `.privateOnly` save writes
            // `private_supply_stock.json`, read legacy `supply_stock.json` once
            // for private supplies and any shared supply missing locally, while
            // preserving existing local values for shared supplies.
            let newest = loadValid([String: SupplyStock].self, local: local, cloud: legacyCloud)?.value ?? localStock
            let legacyOnlyShared = newest.filter { sharedSupplies.contains($0.key) && localStock[$0.key] == nil }
            let sharedStock = localStock.filter { sharedSupplies.contains($0.key) }
            let privateStock = newest.filter { !sharedSupplies.contains($0.key) }
            return legacyOnlyShared
                .merging(sharedStock) { _, localValue in localValue }
                .merging(privateStock) { _, privateValue in privateValue }
        }
        let newest = loadValid([String: SupplyStock].self, local: local, cloud: privateCloud)?.value ?? localStock
        let sharedStock = localStock.filter { sharedSupplies.contains($0.key) }
        let privateStock = newest.filter { !sharedSupplies.contains($0.key) }
        return sharedStock.merging(privateStock) { _, privateValue in privateValue }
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
        forceMirrorUpdate: Bool = false
    ) throws {
        let localData = try encoder.encode(stock)
        let privateStock = stock.filter { !sharedSupplies.contains($0.key) }
        let cloudData = mirror == .all ? localData : try encoder.encode(privateStock)
        let localURL = scopedLocal(Self.supplyStockFilename, householdId: householdId)
        try writeHouseholdFiles([(Self.supplyStockFilename, localData, cloudData)],
                                householdId: householdId, mirror: mirror, forceCloudMirror: forceMirrorUpdate) {
            guard let previous = loadValid([String: SupplyStock].self, local: localURL, cloud: nil)?.value else {
                return false
            }
            return previous.filter { !sharedSupplies.contains($0.key) } == privateStock
        }
    }

    @discardableResult
    func saveSupplyStock(
        _ stock: [String: SupplyStock],
        for householdId: UUID,
        mirror: TaskMirror,
        sharedSupplies: Set<String> = [],
        forceMirrorUpdate: Bool = false
    ) -> Bool {
        do {
            try writeSupplyStock(
                stock,
                for: householdId,
                mirror: mirror,
                sharedSupplies: sharedSupplies,
                forceMirrorUpdate: forceMirrorUpdate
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
        if isAwaitingCloudReconciliation,
           let cloud = cloudURL(for: Self.indexFilename),
           let remote = loadValid(HouseholdIndex.self, local: cloud, cloud: nil, validate: validate) {
            adoptRemoteIndexOverBootstrap()
            return remote.value
        }
        return loadValid(HouseholdIndex.self, local: householdIndexURL, cloud: cloudURL(for: Self.indexFilename), validate: validate)?.value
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
        return dualWrite(data, local: householdIndexURL, filename: Self.indexFilename)
    }

    /// A pending index can be replaced wholesale by the downloaded one.
    /// Check before accepting an invitation and again at the commit boundary.
    func requireReconciledIndexForInvitation() throws {
        if isAwaitingCloudReconciliation {
            throw IncomingHouseholdShareError.awaitingHouseholdIndex
        }
    }

    /// Invitation registration must persist its index before publishing a new
    /// active home; otherwise a relaunch can lose an apparently successful join.
    func saveHouseholdIndexReliably(_ index: HouseholdIndex) throws {
        try requireReconciledIndexForInvitation()
        let data = try encoder.encode(index)
        let changed = try writeLocal(data, to: householdIndexURL)
        saveDeviceState(activeHouseholdId: index.activeHouseholdId)
        mirrorToCloud(data, at: cloudURL(for: Self.indexFilename), after: householdIndexURL, changed: changed)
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
        let foldersErased = !folders.contains { fileManager.fileExists(atPath: $0.path) }
        let copiesErased = eraseFromKeptCompletions(householdId)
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

    /// The open home plus every other home of `households` this user owns.
    /// Nil if one of them can't be read in full on this device, or iCloud
    /// hasn't said which homes there are, rather than a backup that silently
    /// leaves chores out.
    func exportBackup(householdId: UUID, mirrors: [UUID: TaskMirror], households: [Household] = []) -> Data? {
        // Nothing read here reaches the open workspace, so it still has to
        // load any newer iCloud copy.
        let known = knownDates
        defer { knownDates = known }
        let owned = households.filter(\.ownerIsCurrentUser)
        let others = owned.filter { $0.id != householdId }
        // Checks every home, so that each pending download gets started.
        let pending = ([householdId] + others.map(\.id)).filter {
            isAwaitingDownload($0, mirror: mirrors[$0] ?? .all, isOpen: $0 == householdId)
        }
        guard !isAwaitingCloudReconciliation, pending.isEmpty, let open = backupRecords(of: householdId, mirror: mirrors[householdId] ?? .all) else {
            return nil
        }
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
            profile: loadProfile(),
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
        guard !isDamaged([HouseholdTask].self, "tasks.json", householdId: householdId, mirror: mirror),
              !isDamaged([String: SupplyStock].self, Self.supplyStockFilename, householdId: householdId, mirror: mirror)
        else { return nil }
        let tasks = loadTasks(for: householdId, mirror: mirror)
        let stock = loadSupplyStock(
            for: householdId, mirror: mirror, sharedSupplies: DataStore.sharedSupplyNames(in: tasks)
        )
        return (tasks, stock)
    }

    /// Whether a home's file is saved but no copy of it decodes. A shared
    /// home's chores come from the local copy alone, so only that one counts.
    private func isDamaged<Value: Decodable>(
        _ type: Value.Type, _ name: String, householdId: UUID, mirror: TaskMirror
    ) -> Bool {
        let cloud = mirror == .all ? scopedCloud(name, householdId: householdId) : nil
        let copies = [scopedLocal(name, householdId: householdId), cloud].compactMap { $0 }
            .filter { fileManager.fileExists(atPath: $0.path) }
        return !copies.isEmpty && copies.allSatisfy { url in
            (try? Data(contentsOf: url)).flatMap { try? decoder.decode(type, from: $0) } == nil
        }
    }

    /// Whether some of a home's records haven't reached this device. A home
    /// that isn't open may have no local copy at all, and a shared one's
    /// chores arrive only by CloudKit once it has been opened.
    private func isAwaitingDownload(_ householdId: UUID, mirror: TaskMirror, isOpen: Bool) -> Bool {
        let names = [Self.completionsFilename] + Self.openHouseholdFilenames
        let undownloaded = householdCloudFiles(names, householdId: householdId, mirror: mirror)
            .filter { isUndownloaded($0.lastPathComponent, in: $0.deletingLastPathComponent()) }
        guard undownloaded.isEmpty else { return true }
        guard !fileManager.fileExists(atPath: localTaskFiles(householdId).tasks.path) else { return false }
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
            try writeTaskFiles(sanitized.tasks, for: householdId, mirror: destinationMirror)
        } catch {
            logger.error("Could not restore tasks: \(error.localizedDescription)")
            throw BackupImportError.saveFailed
        }
        guard saveProfile(sanitized.profile),
              saveCompletions(rescopedCompletions, mirrors: mirrors, restoring: true),
              sanitized.supplyStock.map({
                  saveSupplyStock(
                      $0,
                      for: householdId,
                      mirror: destinationMirror,
                      sharedSupplies: destinationSharedSupplies,
                      forceMirrorUpdate: true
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
        knownDates = [:]
        writtenCompletions = [:]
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
