import Foundation
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "TaskStore")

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

    /// Unit tests, including DataStore's internal TaskStore, must never reach
    /// application Documents or iCloud. Explicit roots also make recovery tests
    /// independent of the host's account and filesystem state.
    init(directory: URL? = nil, cloudDirectory: URL? = nil, cloudProbe: CloudPathProbe? = nil) {
        let isTesting = ProcessInfo.processInfo.isRunningUnitTests
        if let directory {
            self.directory = directory
        } else if isTesting {
            self.directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ADultingHDTests", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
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
    ) -> (value: Value, data: Data, recovered: Bool)? {
        let candidates = ([local] + (cloud.map { [$0] } ?? []))
            .filter { fileManager.fileExists(atPath: $0.path) }
            .sorted { modificationDate(of: $0) > modificationDate(of: $1) }
        var recovered = false
        for url in candidates {
            do {
                let data = try Data(contentsOf: url)
                let value = try decoder.decode(type, from: data)
                guard validate(value) else { throw StorageError.invalidData }
                unreadableFiles.remove(url)
                return (value, data, recovered)
            } catch {
                recovered = true
                unreadableFiles.insert(url)
                logger.error("Could not load \(url.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            }
        }
        return nil
    }

    private func modificationDate(of url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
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
        if !unreadableFiles.contains(url),
           (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) == data.count,
           (try? Data(contentsOf: url)) == data { return false }
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if unreadableFiles.contains(url), fileManager.fileExists(atPath: url.path) {
            let recoveryURL = url.appendingPathExtension("recovery-\(UUID().uuidString)")
            try fileManager.copyItem(at: url, to: recoveryURL)
            unreadableFiles.remove(url)
        }
        try data.write(to: url, options: .atomic)
        guard try Data(contentsOf: url) == data else { throw StorageError.verificationFailed }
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

    /// Writes `data` locally and `cloudData` (default: the same bytes) to iCloud.
    private func dualWriteAt(_ data: Data, local: URL, cloud: URL?, cloudData: Data? = nil) {
        do {
            let changed = try writeLocal(data, to: local)
            mirrorToCloud(cloudData ?? data, at: cloud, after: local, changed: changed)
        } catch {
            logger.error("Could not save \(local.lastPathComponent, privacy: .public): \(error.localizedDescription)")
        }
    }

    /// Convenience overload for flat (non-scoped) files: the household
    /// index, profile, and completions. These are shared by every household,
    /// so while a fresh-install bootstrap is unreconciled with iCloud they
    /// stay local-only and cannot replace the user's synced copies.
    private func dualWrite(_ data: Data, local: URL, filename: String) {
        if isAwaitingCloudReconciliation {
            do { try writeLocal(data, to: local) } catch {
                logger.error("Could not save \(local.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            }
            return
        }
        dualWriteAt(data, local: local, cloud: cloudURL(for: filename))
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
        // A stalled iCloud Drive may still hold the user's index, so the
        // bootstrap waits to reconcile whenever iCloud is set up at all.
        if configuredICloudURL != nil {
            try? fileManager.createDirectory(at: documentsURL, withIntermediateDirectories: true)
            fileManager.createFile(atPath: reconciliationMarkerURL.path, contents: Data())
            reconciliationMarkerExists = true
        }
        saveHouseholdIndex(index)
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
    /// newest readable copy, considering the iCloud one only when asked.
    /// With `.privateOnly`, shared records come from the local copy alone:
    /// CloudKit delivers them, and a full iCloud copy left from before
    /// sharing must not override that. Private records come from whichever
    /// of the local copy and the private iCloud copy is newer. Nil when no
    /// copy could be read.
    private func loadMirrored<Value: Identifiable>(
        mirror: TaskMirror,
        isPrivate: (Value) -> Bool,
        read: (_ includeCloud: Bool) -> [Value]?
    ) -> [Value]? where Value.ID == UUID {
        guard mirror != .all else { return read(true) }
        let local = read(false)
        guard let newest = read(true) ?? local else { return nil }
        let shared = (local ?? []).filter { !isPrivate($0) }
        let sharedIDs = Set(shared.map(\.id))
        return shared + newest.filter { isPrivate($0) && !sharedIDs.contains($0.id) }
    }

    func loadTasks(for householdId: UUID, mirror: TaskMirror) -> [HouseholdTask] {
        let local = (tasks: scopedLocal("tasks.json", householdId: householdId),
                     planning: scopedLocal("task_planning.json", householdId: householdId))
        let cloud = scopedCloud(Self.cloudFilename("tasks.json", mirror: mirror), householdId: householdId).map {
            (tasks: $0, planning: scopedCloud(Self.cloudFilename("task_planning.json", mirror: mirror),
                                              householdId: householdId) ?? $0)
        }
        let loaded = loadMirrored(mirror: mirror, isPrivate: mirror.carries) {
            loadTaskFiles(local, cloud: $0 ? cloud : nil)
        } ?? []
        logger.info("Loaded \(loaded.count) tasks for household \(householdId.uuidString, privacy: .public)")
        return loaded
    }

    /// The newest readable copy of `tasks.json`, with its planning sidecar restored.
    private func loadTaskFiles(_ local: (tasks: URL, planning: URL), cloud: (tasks: URL, planning: URL)?) -> [HouseholdTask]? {
        guard let loaded = loadValid([HouseholdTask].self, local: local.tasks, cloud: cloud?.tasks,
                                     validate: { Set($0.map(\.id)).count == $0.count }) else {
            return nil
        }
        let sourceFields = (try? decoder.decode([StoredTaskPlanningFields].self, from: loaded.data)) ?? []
        let metadata = loadValid([TaskPlanningMetadata].self, local: local.planning, cloud: cloud?.planning)?.value ?? []
        return Self.restoringPlanningMetadata(loaded.value, sourceFields: sourceFields, metadata: metadata)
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

    /// Writes a household file locally, and its `mirror` share to iCloud
    /// (under `cloudFilename`).
    private func writeMirrored(_ file: (name: String, local: Data, cloud: Data), householdId: UUID, mirror: TaskMirror) {
        dualWriteAt(file.local, local: scopedLocal(file.name, householdId: householdId),
                    cloud: scopedCloud(Self.cloudFilename(file.name, mirror: mirror), householdId: householdId),
                    cloudData: file.cloud)
    }

    func saveTasks(_ tasks: [HouseholdTask], for householdId: UUID, mirror: TaskMirror) {
        guard let files = try? taskFileWrites(tasks, mirror: mirror) else { return }
        for file in files {
            writeMirrored(file, householdId: householdId, mirror: mirror)
        }
        logger.info("Saved \(tasks.count) tasks for household \(householdId.uuidString, privacy: .public)")
    }

    /// Joining/merging may only retire a source after every destination file
    /// is safely on disk. Cloud availability never determines local durability.
    func saveWorkspaceReliably(
        tasks: [HouseholdTask],
        supplyStock: [String: SupplyStock],
        for householdId: UUID,
        mirror: TaskMirror
    ) throws {
        let stock = try encoder.encode(supplyStock)
        let files = try taskFileWrites(tasks, mirror: mirror)
            .map { (name: $0.name, cloudName: Self.cloudFilename($0.name, mirror: mirror), local: $0.local, cloud: $0.cloud) }
            + [(name: "supply_stock.json", cloudName: "supply_stock.json", local: stock, cloud: stock)]
        let changed = try files.map { try writeLocal($0.local, to: scopedLocal($0.name, householdId: householdId)) }
        for (file, changed) in zip(files, changed) {
            mirrorToCloud(file.cloud, at: scopedCloud(file.cloudName, householdId: householdId),
                          after: scopedLocal(file.name, householdId: householdId), changed: changed)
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

    func saveProfile(_ profile: UserProfile) {
        guard let data = try? encoder.encode(profile) else { return }
        dualWrite(data, local: profileURL, filename: "profile.json")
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
        return loadMirrored(mirror: mirror, isPrivate: mirror.carries) {
            loadValid([TaskCompletion].self, local: local, cloud: $0 ? cloud : nil, validate: Self.uniqueIDs)?.value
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

    func saveCompletions(_ completions: [TaskCompletion], mirrors: [UUID: TaskMirror]) {
        let writable = mirrors.filter { !isDownloadingCompletions($0.key, mirror: $0.value) }
        let byHousehold = Dictionary(grouping: completions.filter { $0.householdId.map { writable[$0] != nil } ?? false },
                                     by: { $0.householdId! })
        // The history grows without bound; skip pretty-printing it.
        for (householdId, mirror) in writable {
            let own = byHousehold[householdId] ?? []
            guard let data = try? compactEncoder.encode(own), writtenCompletions[householdId] != data else { continue }
            if own.isEmpty, !fileManager.fileExists(atPath: scopedLocal(Self.completionsFilename, householdId: householdId).path) {
                continue
            }
            let cloud = mirror == .all ? data : (try? compactEncoder.encode(own.filter(mirror.carries))) ?? data
            writeMirrored((Self.completionsFilename, data, cloud), householdId: householdId, mirror: mirror)
            writtenCompletions[householdId] = data
        }
        let global = completions.filter { $0.householdId.map { writable[$0] == nil } ?? true }
        guard let data = try? compactEncoder.encode(global) else { return }
        dualWrite(data, local: completionsURL, filename: Self.completionsFilename)
    }

    // MARK: - Supply Stock (legacy flat — migration only)

    func loadSupplyStockLegacy() -> [String: SupplyStock]? {
        loadValid([String: SupplyStock].self, local: supplyStockURL, cloud: cloudURL(for: "supply_stock.json"))?.value
    }

    // MARK: - Supply Stock (per-household scoped)

    func loadSupplyStock(for householdId: UUID) -> [String: SupplyStock] {
        loadValid([String: SupplyStock].self,
                  local: scopedLocal("supply_stock.json", householdId: householdId),
                  cloud: scopedCloud("supply_stock.json", householdId: householdId))?.value ?? [:]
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

    func saveSupplyStock(_ stock: [String: SupplyStock], for householdId: UUID) {
        guard let data = try? encoder.encode(stock) else { return }
        let local = scopedLocal("supply_stock.json", householdId: householdId)
        let cloud = scopedCloud("supply_stock.json", householdId: householdId)
        dualWriteAt(data, local: local, cloud: cloud)
    }

    // MARK: - Household Index

    /// Per-device state. Each device keeps its own active household, so
    /// switching homes on a phone doesn't switch the Mac too.
    private struct DeviceState: Codable {
        var activeHouseholdId: UUID?
    }

    /// The synced index with this device's own active household applied.
    /// Falls back to the synced value on first run after updating, or when
    /// the household this device had open was removed elsewhere.
    func loadHouseholdIndex() -> HouseholdIndex? {
        guard var index = loadSyncedHouseholdIndex() else { return nil }
        if let data = try? Data(contentsOf: deviceStateURL),
           let localID = (try? decoder.decode(DeviceState.self, from: data))?.activeHouseholdId,
           index.households.contains(where: { $0.id == localID }) {
            index.activeHouseholdId = localID
        }
        return index
    }

    private var lastSavedActiveHouseholdId: UUID?

    private func saveDeviceState(activeHouseholdId: UUID) {
        guard activeHouseholdId != lastSavedActiveHouseholdId else { return }
        lastSavedActiveHouseholdId = activeHouseholdId
        guard let data = try? encoder.encode(DeviceState(activeHouseholdId: activeHouseholdId)) else { return }
        _ = try? writeLocal(data, to: deviceStateURL)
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

    func saveHouseholdIndex(_ index: HouseholdIndex) {
        saveDeviceState(activeHouseholdId: index.activeHouseholdId)
        guard let data = try? encoder.encode(index) else { return }
        dualWrite(data, local: householdIndexURL, filename: Self.indexFilename)
    }

    /// Invitation registration must persist its index before publishing a new
    /// active home; otherwise a relaunch can lose an apparently successful join.
    func saveHouseholdIndexReliably(_ index: HouseholdIndex) throws {
        let data = try encoder.encode(index)
        let changed = try writeLocal(data, to: householdIndexURL)
        saveDeviceState(activeHouseholdId: index.activeHouseholdId)
        mirrorToCloud(data, at: cloudURL(for: Self.indexFilename), after: householdIndexURL, changed: changed)
    }

    func deleteHouseholdDirectory(_ householdId: UUID) {
        writtenCompletions[householdId] = nil
        try? fileManager.removeItem(at: Self.householdDir(householdId, in: documentsURL))
        if let iCloudURL {
            try? fileManager.removeItem(at: Self.householdDir(householdId, in: iCloudURL))
        }
        logger.info("Deleted household directory \(householdId.uuidString, privacy: .public)")
    }

    // MARK: - Legacy household profiles file (migration only)

    func loadLegacyHouseholdProfiles() -> [UserProfile]? {
        loadValid([UserProfile].self, local: householdURL, cloud: cloudURL(for: "household.json"))?.value
    }

    // MARK: - Export/Import

    struct AppBackup: Codable {
        let version: Int
        let exported: String
        let tasks: [HouseholdTask]
        let profile: UserProfile
        let completions: [TaskCompletion]

        var exportedAt: Date? { ISO8601DateFormatter().date(from: exported) }
    }

    func exportBackup(householdId: UUID, mirrors: [UUID: TaskMirror]) -> Data? {
        let backup = AppBackup(
            version: 1,
            exported: ISO8601DateFormatter().string(from: Date()),
            tasks: loadTasks(for: householdId, mirror: mirrors[householdId] ?? .all),
            profile: loadProfile(),
            completions: loadCompletions(mirrors: mirrors)
        )
        return try? encoder.encode(backup)
    }

    /// Decodes and validates a backup without touching storage. Returns
    /// `nil` for undecodable files and backups with duplicate IDs.
    nonisolated static func decodeBackup(_ data: Data) -> AppBackup? {
        guard let backup = try? makeDecoder().decode(AppBackup.self, from: data),
              Set(backup.tasks.map(\.id)).count == backup.tasks.count,
              Set(backup.completions.map(\.id)).count == backup.completions.count
        else { return nil }
        return backup
    }

    func importBackup(from data: Data, householdId: UUID, mirrors: [UUID: TaskMirror]) -> Bool {
        guard let backup = Self.decodeBackup(data) else {
            logger.error("Rejected unreadable or invalid backup")
            return false
        }
        importBackup(backup, householdId: householdId, mirrors: mirrors)
        return true
    }

    func importBackup(_ backup: AppBackup, householdId: UUID, mirrors: [UUID: TaskMirror]) {
        saveTasks(backup.tasks, for: householdId, mirror: mirrors[householdId] ?? .all)
        saveProfile(backup.profile)
        saveCompletions(backup.completions, mirrors: mirrors)
        logger.info("Imported backup with \(backup.tasks.count) tasks into household \(householdId.uuidString, privacy: .public)")
    }

    // MARK: - Reset

    func resetAllData() {
        // Remove legacy flat files
        try? fileManager.removeItem(at: tasksURL)
        try? fileManager.removeItem(at: supplyStockURL)
        try? fileManager.removeItem(at: householdURL)
        // Remove global files
        try? fileManager.removeItem(at: profileURL)
        try? fileManager.removeItem(at: completionsURL)
        writtenCompletions = [:]
        // Remove household directories (both local and iCloud)
        let localHouseholds = documentsURL.appendingPathComponent("households", isDirectory: true)
        try? fileManager.removeItem(at: localHouseholds)
        if let cloud = iCloudURL {
            try? fileManager.removeItem(at: cloud.appendingPathComponent("households", isDirectory: true))
        }
        try? fileManager.removeItem(at: householdIndexURL)
        try? fileManager.removeItem(at: deviceStateURL)
        lastSavedActiveHouseholdId = nil
        if let cloudIndex = cloudURL(for: Self.indexFilename) {
            try? fileManager.removeItem(at: cloudIndex)
        }
        logger.info("All data reset")
    }
}
