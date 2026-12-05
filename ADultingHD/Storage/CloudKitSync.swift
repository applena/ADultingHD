import Foundation
import CloudKit
import os
#if os(macOS)
import Security
#endif

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "CloudKitSync")


// MARK: - CloudKit record type names

enum RecordType {
    static let task       = "HouseholdTask"
    static let personalTaskTombstone = "PersonalTaskTombstone"
    static let completion = "TaskCompletion"
    static let profile    = "MemberProfile"
    /// Needs the Production schema deployed before a build that writes it
    /// ships: a query for an unknown type fails the whole pull.
    static let supplyStock = "SupplyStock"
    /// Root record for the shared household zone. CKShare needs a concrete
    /// root record to hang off of; this is that placeholder. Record type
    /// names must NOT start with `_` — those are reserved by CloudKit and
    /// saving one will fail.
    static let householdRoot = "HouseholdRoot"
}

private enum RootRecordName {
    static let household = "household-root"
}

enum ZoneName {
    /// The pre-multi-household zone retained only for migrating existing users.
    static let household = "HouseholdZone"

    /// CloudKit zones are the sharing boundary, so every new local household
    /// must have an identity that cannot collide with a prior share.
    static func uniqueHousehold(for id: UUID) -> String {
        "Household-\(id.uuidString)"
    }
}

// MARK: - Record database seam

/// The record reads and writes household sync makes. `CKDatabase` provides
/// them; tests substitute a fake to check exactly what each mutation sends.
protocol CloudKitRecordDatabase: Sendable {
    func modifyRecords(
        saving recordsToSave: [CKRecord],
        deleting recordIDsToDelete: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        atomically: Bool
    ) async throws -> (
        saveResults: [CKRecord.ID: Result<CKRecord, any Error>],
        deleteResults: [CKRecord.ID: Result<Void, any Error>]
    )

    /// One page of `query` in `zoneID`, or the page after `cursor`.
    func recordsPage(
        matching query: CKQuery, in zoneID: CKRecordZone.ID, continuingFrom cursor: CKQueryOperation.Cursor?
    ) async throws -> (records: [CKRecord], cursor: CKQueryOperation.Cursor?)

    /// What changed in `zoneID` since `token` (an archived
    /// `CKServerChangeToken`), or everything when `token` is nil.
    func zoneChanges(in zoneID: CKRecordZone.ID, since token: Data?) async throws -> CloudKitZoneChanges
}

extension CKDatabase: CloudKitRecordDatabase {
    func recordsPage(
        matching query: CKQuery, in zoneID: CKRecordZone.ID, continuingFrom cursor: CKQueryOperation.Cursor?
    ) async throws -> (records: [CKRecord], cursor: CKQueryOperation.Cursor?) {
        let page = if let cursor {
            try await records(continuingMatchFrom: cursor, resultsLimit: CKQueryOperation.maximumResults)
        } else {
            try await records(matching: query, inZoneWith: zoneID, resultsLimit: CKQueryOperation.maximumResults)
        }
        return (try page.matchResults.map { try $0.1.get() }, page.queryCursor)
    }

    func zoneChanges(in zoneID: CKRecordZone.ID, since token: Data?) async throws -> CloudKitZoneChanges {
        let since = try token.flatMap {
            try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        let changes = try await recordZoneChanges(inZoneWith: zoneID, since: since)
        return CloudKitZoneChanges(
            changed: try changes.modificationResultsByID.values.map { try $0.get().record },
            deleted: changes.deletions.map(\.recordID),
            token: try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true),
            moreComing: changes.moreComing
        )
    }
}

// MARK: - CloudKitSync

/// Manages CloudKit sharing for households. Each `Household` maps to a single
/// custom `CKRecordZone`. When `ownerIsCurrentUser` is true the zone lives in
/// the user's `privateCloudDatabase`; when false, it lives in `sharedCloudDatabase`
/// owned by the inviter. All push/pull/share APIs take a `Household` so a
/// single device with multiple households (some owned, some joined) routes
/// each operation to the correct zone + database.
@MainActor
final class CloudKitSync {

    static let shared = CloudKitSync()
    nonisolated static let containerIdentifier = CloudConfig.containerID

    var isAvailable = false
    var syncError: String?

    // Lazy so the CKContainer is only constructed when CloudKit is actually used.
    // CKContainer(identifier:) traps when the iCloud entitlement is missing
    // (e.g. unsigned builds for tests with CODE_SIGNING_ALLOWED=NO), so eager
    // construction would crash the host app at launch during test runs even
    // though all real CloudKit code paths are gated behind isHouseholdSharingEnabled.
    private lazy var container = CKContainer(identifier: Self.containerIdentifier)
    private var privateDB: CKDatabase { container.privateCloudDatabase }
    private var sharedDB: CKDatabase { container.sharedCloudDatabase }

    /// Expose the container so SwiftUI share-sheet wrappers (UICloudSharingController)
    /// can be constructed. Safe to read only after setup() has marked `isAvailable`.
    var cloudContainer: CKContainer { container }

    /// In-memory dedupe of zoneNames whose subscription was saved this
    /// session, so repeated `setupSubscriptions(for:)` calls don't keep
    /// hitting `fetchAllSubscriptions`. Cleared on relaunch — the underlying
    /// CloudKit subscription persists server-side.
    private var configuredSubscriptionZones: Set<String> = []

    /// Test substitutes for the private and shared databases' record I/O.
    private let recordDatabases: (owned: any CloudKitRecordDatabase, joined: any CloudKitRecordDatabase)?
    private let zoneCache: CloudKitZoneCache

    private init() {
        recordDatabases = nil
        zoneCache = CloudKitZoneCache(directory: CloudKitZoneCache.defaultDirectory)
    }

    /// A sync client whose record I/O goes to `owned` (households this user
    /// owns) and `joined` (households shared with them), marked available.
    /// Sharing, subscriptions, and `setup()` still use the real container.
    /// The zone cache stays in memory unless `zoneCacheDirectory` is given.
    init(owned: any CloudKitRecordDatabase, joined: any CloudKitRecordDatabase, zoneCacheDirectory: URL? = nil) {
        recordDatabases = (owned, joined)
        zoneCache = CloudKitZoneCache(directory: zoneCacheDirectory)
        isAvailable = true
    }

    // MARK: - Setup

    func setup() async {
        guard Self.runtimeSupportsCloudKit else {
            isAvailable = false
            syncError = "This installation is not signed for household sharing."
            return
        }
        do {
            let status = try await container.accountStatus()
            guard status == .available else {
                logger.info("☁️ iCloud not available: \(String(describing: status), privacy: .private)")
                syncError = "iCloud account status: \(status)"
                isAvailable = false
                return
            }
            isAvailable = true
            syncError = nil
            logger.info("☁️ CloudKit ready")
        } catch {
            logger.error("☁️ CloudKit setup failed: \(error.localizedDescription, privacy: .private)")
            syncError = error.localizedDescription
            isAvailable = false
        }
    }

    /// SecTask is public on macOS only. The generated signing flag rejects
    /// unsigned iOS builds before CKContainer can trap; deploy.sh validates
    /// actual release entitlements after signing. CloudKit integration tests
    /// additionally require an explicit opt-in and a signed host.
    nonisolated static var runtimeSupportsCloudKit: Bool {
        guard signingExpected(Bundle.main.object(forInfoDictionaryKey: "CloudKitSigningExpected")) else { return false }
        let environment = ProcessInfo.processInfo.environment
        guard !ProcessInfo.processInfo.isRunningUnitTests || environment["CLOUDKIT_INTEGRATION_TESTS"] == "1" else { return false }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String]
        let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String]
        return permitsCloudKit(services: services, containers: containers)
        #else
        return true
        #endif
    }

    nonisolated static func signingExpected(_ value: Any?) -> Bool {
        (value as? String)?.uppercased() == "YES" || (value as? Bool) == true
    }

    nonisolated static func permitsCloudKit(services: [String]?, containers: [String]?) -> Bool {
        services?.contains("CloudKit") == true && containers?.contains(containerIdentifier) == true
    }

    nonisolated static func validateContainerIdentifier(_ identifier: String) throws {
        guard identifier == containerIdentifier else { throw CloudKitSyncError.invalidShareContainer }
    }

    nonisolated static func subscriptionID(for household: Household) -> String {
        if household.ownerIsCurrentUser {
            return "household-private-zone-\(household.zoneName)"
        }
        // A database subscription covers every owner's zones. CloudKit does
        // not permit zone subscriptions in the shared database.
        return "household-shared-database-changes"
    }

    /// Ensure the household's zone exists in `privateCloudDatabase`. No-op
    /// for joined households — CloudKit auto-mirrors the owner's zone into
    /// our `sharedCloudDatabase` when the share is accepted.
    private func ensureOwnedZoneExists(for household: Household) async throws {
        guard household.ownerIsCurrentUser else { return }
        let zones = try await privateDB.allRecordZones()
        if zones.contains(where: { $0.zoneID.zoneName == household.zoneName }) { return }
        _ = try await privateDB.save(CKRecordZone(zoneName: household.zoneName))
        logger.info("☁️ Created zone \(household.zoneName, privacy: .private)")
    }

    func setupSubscriptions(for household: Household) async {
        guard isAvailable else { return }
        let subscriptionID = Self.subscriptionID(for: household)
        guard !configuredSubscriptionZones.contains(subscriptionID) else { return }
        do {
            let db = database(for: household)
            let zoneID = zoneID(for: household)
            let existing = try await db.allSubscriptions()
            if !existing.contains(where: { $0.subscriptionID == subscriptionID }) {
                let sub: CKSubscription = household.ownerIsCurrentUser
                    ? CKRecordZoneSubscription(zoneID: zoneID, subscriptionID: subscriptionID)
                    : CKDatabaseSubscription(subscriptionID: subscriptionID)
                let info = CKSubscription.NotificationInfo()
                info.shouldSendContentAvailable = true
                sub.notificationInfo = info
                _ = try await db.save(sub)
                logger.info("☁️ CloudKit change subscription registered")
            }
            configuredSubscriptionZones.insert(subscriptionID)
        } catch {
            logger.error("☁️ Subscription setup failed: \(error.localizedDescription)")
        }
    }

    /// Permanently removes a household's CloudKit data before its local row is
    /// deleted. Owners delete the private zone, which also removes its share
    /// and revokes every participant. Joined users delete their share record
    /// from the shared database, which leaves the owner's household intact.
    func removeHouseholdCloudData(for household: Household) async throws {
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }

        do {
            if household.ownerIsCurrentUser {
                let zones = try await privateDB.allRecordZones()
                let exists = zones.contains { $0.zoneID.zoneName == household.zoneName }
                if exists {
                    do {
                        _ = try await privateDB.deleteRecordZone(withID: zoneID(for: household))
                        logger.info("☁️ Deleted household zone \(household.zoneName, privacy: .private) and revoked participants")
                    } catch {
                        // A second device may have completed the deletion
                        // after the zone list was fetched. Treat that race as
                        // already-cleaned data so local deletion can finish.
                        if !isMissingCloudKitObject(error) { throw error }
                    }
                }
            } else {
                let rootID = rootRecordID(for: household)
                do {
                    let root = try await sharedDB.record(for: rootID)
                    if let shareReference = root.share {
                        _ = try await sharedDB.deleteRecord(withID: shareReference.recordID)
                        logger.info("☁️ Left shared household zone \(household.zoneName, privacy: .private)")
                    }
                } catch {
                    // A zone already removed by its owner is already cleaned
                    // up from this participant's point of view.
                    if !isMissingCloudKitObject(error) { throw error }
                }
            }
            configuredSubscriptionZones.remove(Self.subscriptionID(for: household))
            zoneCache.remove(zoneKey(for: household))
        } catch let error as CloudKitSyncError {
            throw error
        } catch {
            throw CloudKitSyncError.householdCleanupFailed(underlying: error)
        }
    }

    /// Read-only check for whether an owned household already has a live
    /// CKShare, without creating one. `createOrFetchShare` can't be reused
    /// for this — its first-time-setup path creates the zone/root/share on
    /// demand, which would silently start sharing a household that was
    /// never actually shared. Needed because builds before this feature
    /// never persisted `Household.shareRecordName`, so an owned household
    /// shared under an older build can still show it as `nil`.
    func hasExistingShare(for household: Household) async throws -> Bool {
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }
        guard household.ownerIsCurrentUser else { return false }
        let zones = try await privateDB.allRecordZones()
        guard zones.contains(where: { $0.zoneID.zoneName == household.zoneName }) else { return false }
        do {
            let root = try await privateDB.record(for: rootRecordID(for: household))
            return root.share != nil
        } catch {
            // A genuinely missing root proves there is no live share. Every
            // other CloudKit error is inconclusive and must propagate so
            // callers that may delete local data can fail closed.
            guard isMissingCloudKitObject(error) else { throw error }
            return false
        }
    }

    /// Whether an owned household's recorded share exists and has anyone
    /// in it besides the owner. Throws when CloudKit can't tell.
    func ownedShareHasParticipants(for household: Household) async throws -> Bool {
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }
        guard let shareRecordName = household.shareRecordName else { return false }
        do {
            let shareID = CKRecord.ID(recordName: shareRecordName, zoneID: zoneID(for: household))
            let share = try await privateDB.record(for: shareID) as? CKShare
            return share?.participants.contains { $0.role != .owner } ?? false
        } catch {
            guard isMissingCloudKitObject(error) else { throw error }
            return false
        }
    }

    // MARK: - Push (local → CloudKit)

    @discardableResult
    func pushTasks(
        _ tasks: [HouseholdTask],
        personalTaskIDs: Set<UUID> = [],
        deletingPersonalTaskIDs: Set<UUID> = [],
        personalCompletionCleanupHouseholds: [Household] = [],
        household: Household
    ) async -> Bool {
        guard isAvailable else { return false }
        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let db = recordDatabase(for: household)
        let personalIDs = personalTaskIDs.union(tasks.filter(\.isPersonal).map(\.id))
        let sharedTasks = tasks.filter { !$0.isPersonal && !personalIDs.contains($0.id) }
        let records = sharedTasks.map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
            + personalIDs.map {
                PersonalTaskTombstone(taskID: $0).toCKRecord(zoneID: zoneID, parentRecordID: rootID)
            }
        let cleanup: PersonalTaskCleanup
        do {
            cleanup = try await personalTaskCleanup(
                personalIDs: personalIDs, releasedIDs: deletingPersonalTaskIDs, in: db, zoneID: zoneID
            )
        } catch {
            logger.error("☁️ Could not enumerate personal cleanup records: \(error.localizedDescription)")
            syncError = error.localizedDescription
            return false
        }
        guard await saveRecords([], deleting: cleanup.releasedTaskRecords, in: db) else { return false }
        let saved = await saveRecords(records, deleting: cleanup.recordsToDelete, in: db)
        guard saved else { return false }
        return await purgePersonalCompletions(
            for: personalIDs,
            from: personalCompletionCleanupHouseholds,
            excluding: household
        )
    }

    func pushProfile(_ profile: UserProfile, household: Household) async -> Bool {
        guard isAvailable else { return false }
        let record = profile.toCKRecord(zoneID: zoneID(for: household), parentRecordID: rootRecordID(for: household))
        return await saveRecords([record], in: recordDatabase(for: household))
    }

    /// Delete task and completion records (by id) in one request.
    func deleteRecords(_ ids: Set<UUID>, household: Household) async -> Bool {
        guard isAvailable else { return false }
        let zoneID = zoneID(for: household)
        return await saveRecords([], deleting: ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID) },
                                 in: recordDatabase(for: household))
    }

    /// Changed supply levels in one batched request.
    func pushSupplyStock(_ stock: [String: SupplyStock], household: Household) async -> Bool {
        guard isAvailable else { return false }
        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let records = SupplyStockRecord.records(stock, zoneID: zoneID, parentRecordID: rootID)
        return await saveRecords(records, in: recordDatabase(for: household))
    }

    /// New completions in one batched request.
    func pushCompletions(_ completions: [TaskCompletion], household: Household) async -> Bool {
        guard isAvailable else { return false }
        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let records = completions.map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
        return await saveRecords(records, in: recordDatabase(for: household))
    }

    /// Upload every record a newly invited participant needs before the share
    /// sheet is presented. Unlike ordinary best-effort sync, this path is
    /// fail-closed: every per-record result must succeed or invite preparation
    /// throws and the user can retry without sending an incomplete household.
    func uploadInitialShareSnapshot(
        tasks: [HouseholdTask],
        profile: UserProfile,
        completions: [TaskCompletion],
        supplyStock: [String: SupplyStock] = [:],
        personalTaskIDs: Set<UUID> = [],
        deletingPersonalTaskIDs: Set<UUID> = [],
        personalCompletionCleanupHouseholds: [Household] = [],
        household: Household
    ) async throws {
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }

        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let db = recordDatabase(for: household)
        // Personal tasks stay in the owner's local workspace and are not part
        // of the household snapshot presented to a new participant.
        let personalIDs = personalTaskIDs.union(tasks.filter(\.isPersonal).map(\.id))
        let sharedTasks = tasks.filter { !$0.isPersonal && !personalIDs.contains($0.id) }
        let sharedCompletions = completions.filter { !personalIDs.contains($0.taskId) }
        let records = sharedTasks.map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
            + personalIDs.map {
                PersonalTaskTombstone(taskID: $0).toCKRecord(zoneID: zoneID, parentRecordID: rootID)
            }
            + sharedCompletions.map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
            + SupplyStockRecord.records(supplyStock, zoneID: zoneID, parentRecordID: rootID)
            // Other members' cached profiles may be stale. Only their own
            // devices can authoritatively publish their profile changes.
            + [profile.toCKRecord(zoneID: zoneID, parentRecordID: rootID)]

        let cleanup: PersonalTaskCleanup
        do {
            cleanup = try await personalTaskCleanup(
                personalIDs: personalIDs, releasedIDs: deletingPersonalTaskIDs, in: db, zoneID: zoneID
            )
        } catch {
            throw CloudKitSyncError.shareCreationFailed(
                detail: "could not enumerate personal cleanup records: \(error.localizedDescription)"
            )
        }
        try await saveRequiredRecords([], deleting: cleanup.releasedTaskRecords, in: db)
        let recordsToDelete = cleanup.recordsToDelete

        // Keep the combined save + delete count within CloudKit's operation
        // limit while retaining exact per-record validation for every batch.
        let batchLimit = 200
        var saveOffset = 0
        var deleteOffset = 0
        while saveOffset < records.count || deleteOffset < recordsToDelete.count {
            let deletesInBatch = min(batchLimit, recordsToDelete.count - deleteOffset)
            let savesInBatch = min(
                batchLimit - deletesInBatch,
                records.count - saveOffset
            )
            let saves = Array(records[saveOffset..<(saveOffset + savesInBatch)])
            let deletes = Array(recordsToDelete[deleteOffset..<(deleteOffset + deletesInBatch)])
            try await saveRequiredRecords(saves, deleting: deletes, in: db)
            saveOffset += savesInBatch
            deleteOffset += deletesInBatch
        }
        guard await purgePersonalCompletions(
            for: personalIDs,
            from: personalCompletionCleanupHouseholds,
            excluding: household
        ) else {
            throw CloudKitSyncError.shareCreationFailed(
                detail: "could not purge personal completions from every household zone"
            )
        }
        logger.info("☁️ Initial share snapshot uploaded: \(records.count) records")
    }

    /// Remote records to remove when tasks become personal or stop being
    /// personal.
    private struct PersonalTaskCleanup {
        /// Task records of tasks leaving personal mode. They may still carry
        /// `isPersonal = 1`, which a `.changedKeys` save that omits the field
        /// does not clear, so they are deleted before the replacement is saved.
        var releasedTaskRecords: [CKRecord.ID]
        /// Personal tasks' shared records and completions, and the released
        /// tasks' tombstones.
        var recordsToDelete: [CKRecord.ID]
    }

    private func personalTaskCleanup(
        personalIDs: Set<UUID>,
        releasedIDs: Set<UUID>,
        in db: any CloudKitRecordDatabase,
        zoneID: CKRecordZone.ID
    ) async throws -> PersonalTaskCleanup {
        let personalTaskRecords = try await existingRecordIDs(
            ofType: RecordType.task, recordNames: Set(personalIDs.map(\.uuidString)), from: db, zoneID: zoneID
        )
        let releasedTaskRecords = try await existingRecordIDs(
            ofType: RecordType.task, recordNames: Set(releasedIDs.map(\.uuidString)), from: db, zoneID: zoneID
        )
        let personalCompletions = try await remoteCompletionIDs(for: personalIDs, from: db, zoneID: zoneID)
        let releasedTombstones = try await existingRecordIDs(
            ofType: RecordType.personalTaskTombstone,
            recordNames: Set(releasedIDs.map { PersonalTaskTombstone.recordID(for: $0, zoneID: zoneID).recordName }),
            from: db,
            zoneID: zoneID
        )
        return PersonalTaskCleanup(
            releasedTaskRecords: Array(releasedTaskRecords),
            recordsToDelete: Array(personalTaskRecords) + personalCompletions + Array(releasedTombstones)
        )
    }

    /// One `modifyRecords` call. When CloudKit fails the batch atomically,
    /// retries each record alone so the real rejection surfaces. Returns the
    /// per-record failures; throws only a request-level error.
    private func modify(
        saving saves: [CKRecord],
        deleting deletes: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        in db: any CloudKitRecordDatabase
    ) async throws -> [String] {
        do {
            let results = try await db.modifyRecords(
                saving: saves, deleting: deletes, savePolicy: savePolicy, atomically: false
            )
            let failures = recordFailureDetails(
                saving: saves, deleting: deletes,
                saveResults: results.saveResults, deleteResults: results.deleteResults
            )
            guard results.saveResults.values.contains(where: Self.isAtomicFailure)
                    || results.deleteResults.values.contains(where: Self.isAtomicFailure) else { return failures }
        } catch where Self.isAtomicCloudKitFailure(error) {}
        logger.error("☁️ Atomic batch failure; retrying \(saves.count) saves and \(deletes.count) deletes individually")
        return await retryRecordsIndividually(saving: saves, deleting: deletes, savePolicy: savePolicy, in: db)
    }

    /// Saves and deletes in batches of 200, keeping existing server fields a
    /// record omits. Records the failure in `syncError` and returns false.
    private func saveRecords(_ records: [CKRecord], deleting recordIDs: [CKRecord.ID] = [], in db: any CloudKitRecordDatabase) async -> Bool {
        guard !records.isEmpty || !recordIDs.isEmpty else { return true }
        let batchLimit = 200
        var saveOffset = 0
        var deleteOffset = 0

        while saveOffset < records.count || deleteOffset < recordIDs.count {
            let deletesInBatch = min(batchLimit, recordIDs.count - deleteOffset)
            let savesInBatch = min(batchLimit - deletesInBatch, records.count - saveOffset)
            let saves = Array(records[saveOffset..<(saveOffset + savesInBatch)])
            let deletes = Array(recordIDs[deleteOffset..<(deleteOffset + deletesInBatch)])
            let failures: [String]
            do {
                failures = try await modify(saving: saves, deleting: deletes, savePolicy: .changedKeys, in: db)
            } catch {
                let details = cloudKitErrorDetails(error)
                logger.error("☁️ Push failed: \(details)")
                syncError = details
                return false
            }
            guard failures.isEmpty else {
                let detail = "CloudKit task sync failed: \(failures.joined(separator: " | "))"
                logger.error("☁️ Push failed: \(detail)")
                syncError = detail
                return false
            }
            saveOffset += savesInBatch
            deleteOffset += deletesInBatch
        }

        if recordIDs.isEmpty {
            logger.info("☁️ Pushed \(records.count) records")
        } else {
            logger.info("☁️ Pushed \(records.count) records and removed \(recordIDs.count) personal-scope records")
        }
        return true
    }

    /// One batch that must land in full (the initial share upload), saved
    /// with every key. Throws `shareCreationFailed` on any failure.
    private func saveRequiredRecords(
        _ records: [CKRecord],
        deleting recordIDs: [CKRecord.ID] = [],
        in db: any CloudKitRecordDatabase
    ) async throws {
        guard !records.isEmpty || !recordIDs.isEmpty else { return }
        let failures: [String]
        do {
            failures = try await modify(saving: records, deleting: recordIDs, savePolicy: .allKeys, in: db)
        } catch {
            let details = cloudKitErrorDetails(error)
            syncError = details
            throw CloudKitSyncError.shareCreationFailed(detail: "initial household upload failed: \(details)")
        }
        guard failures.isEmpty else {
            let detail = "initial household upload failed: \(failures.joined(separator: " | "))"
            syncError = detail
            throw CloudKitSyncError.shareCreationFailed(detail: detail)
        }
        logger.info("☁️ Pushed required batch of \(records.count) records")
    }

    /// CloudKit custom-zone writes are atomic even when `atomically` is false.
    /// A single invalid record therefore makes the other records report only
    /// `batchRequestFailed` (localized as "Atomic failure"). Retry each item
    /// on its own so the server returns the actual rejected field.
    private func retryRecordsIndividually(
        saving records: [CKRecord],
        deleting recordIDs: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        in db: any CloudKitRecordDatabase
    ) async -> [String] {
        var failures: [String] = []
        for record in records {
            do {
                let results = try await db.modifyRecords(
                    saving: [record],
                    deleting: [],
                    savePolicy: savePolicy,
                    atomically: false
                )
                failures.append(contentsOf: recordFailureDetails(
                    saving: [record],
                    deleting: [],
                    saveResults: results.saveResults,
                    deleteResults: results.deleteResults
                ))
            } catch {
                failures.append("save \(record.recordID.recordName): \(cloudKitErrorDetails(error))")
            }
        }
        for recordID in recordIDs {
            do {
                let results = try await db.modifyRecords(
                    saving: [],
                    deleting: [recordID],
                    savePolicy: savePolicy,
                    atomically: false
                )
                failures.append(contentsOf: recordFailureDetails(
                    saving: [],
                    deleting: [recordID],
                    saveResults: results.saveResults,
                    deleteResults: results.deleteResults
                ))
            } catch {
                failures.append("delete \(recordID.recordName): \(cloudKitErrorDetails(error))")
            }
        }
        return failures
    }

    private func recordFailureDetails(
        saving records: [CKRecord],
        deleting recordIDs: [CKRecord.ID],
        saveResults: [CKRecord.ID: Result<CKRecord, Error>],
        deleteResults: [CKRecord.ID: Result<Void, Error>]
    ) -> [String] {
        var failures: [String] = []
        for record in records {
            guard let result = saveResults[record.recordID] else {
                failures.append("save \(record.recordID.recordName): no result returned")
                continue
            }
            if case .failure(let error) = result {
                failures.append("save \(record.recordID.recordName): \(cloudKitErrorDetails(error))")
            }
        }
        for recordID in recordIDs {
            guard let result = deleteResults[recordID] else {
                failures.append("delete \(recordID.recordName): no result returned")
                continue
            }
            // A record that's already gone is already deleted.
            if case .failure(let error) = result, !isMissingCloudKitObject(error) {
                failures.append("delete \(recordID.recordName): \(cloudKitErrorDetails(error))")
            }
        }
        return failures
    }

    /// `CKError.batchRequestFailed` is the per-item representation of an
    /// atomic custom-zone failure. Keep the localized-string check as a
    /// compatibility fallback for older OS releases that surface only the
    /// server's "Atomic failure" text.
    nonisolated static func isAtomicCloudKitFailure(_ error: Error) -> Bool {
        if let cloudKitError = error as? CKError {
            if cloudKitError.code == .partialFailure || cloudKitError.code == .batchRequestFailed {
                return true
            }
            if cloudKitError.partialErrorsByItemID?.values.contains(where: { nestedError in
                if let nestedCloudKitError = nestedError as? CKError {
                    return nestedCloudKitError.code == .partialFailure
                        || nestedCloudKitError.code == .batchRequestFailed
                }
                return containsAtomicFailure(nestedError.localizedDescription)
            }) == true {
                return true
            }
        }
        return containsAtomicFailure(error.localizedDescription)
    }

    private nonisolated static func isAtomicFailure<T>(_ result: Result<T, any Error>) -> Bool {
        if case .failure(let error) = result { isAtomicCloudKitFailure(error) } else { false }
    }

    private nonisolated static func containsAtomicFailure(_ details: String) -> Bool {
        details.localizedCaseInsensitiveContains("atomic failure")
            || details.localizedCaseInsensitiveContains("batch request failed")
    }

    /// Preserve CloudKit's nested per-item errors instead of reducing a
    /// partial failure to its unhelpful top-level "Atomic failure" text.
    private func cloudKitErrorDetails(_ error: Error) -> String {
        guard let cloudKitError = error as? CKError,
              let partialErrors = cloudKitError.partialErrorsByItemID,
              !partialErrors.isEmpty else {
            return error.localizedDescription
        }

        let itemDetails = partialErrors.map { key, itemError in
            let recordName = (key as? CKRecord.ID)?.recordName ?? String(describing: key)
            return "\(recordName): \(itemError.localizedDescription)"
        }
        .sorted()
        .joined(separator: " | ")
        return "\(error.localizedDescription) [\(itemDetails)]"
    }

    // MARK: - Pull (CloudKit → local)

    func pullAllRequired(for household: Household) async throws -> CloudKitPayload {
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }
        do {
            let zone = Dictionary(grouping: try await fetchZone(of: household), by: \.recordType)
            let t = zone[RecordType.task] ?? []
            let tombstones = zone[RecordType.personalTaskTombstone] ?? []
            let c = zone[RecordType.completion] ?? []
            let p = zone[RecordType.profile] ?? []
            let s = zone[RecordType.supplyStock] ?? []
            let personalTaskIDs = Set(tombstones.compactMap(PersonalTaskTombstone.taskID(from:)))
                .union(t.compactMap { task in
                    guard (task["isPersonal"] as? Int ?? 0) == 1 else { return nil }
                    return UUID(uuidString: task.recordID.recordName)
                })
            let profilePairs = p.compactMap { record in
                UserProfile(from: record).map { (profile: $0, creator: record.creatorUserRecordID?.recordName) }
            }
            let decodedProfiles = profilePairs.map(\.profile)
            let formerMemberIDs = zone[CKRecord.SystemType.share]?.lazy.compactMap { $0 as? CKShare }.first
                .flatMap { Self.acceptedUserRecordNames(of: $0, household: household) }
                .map { accepted in
                    Self.formerMemberIDs(profiles: profilePairs.map { ($0.profile.id, $0.creator) }, acceptedUserRecordNames: accepted)
                }
            let inviterName = household.ownerUserRecordName.flatMap { ownerRecordName in
                p.lazy
                    .filter { $0.creatorUserRecordID?.recordName == ownerRecordName }
                    .compactMap { UserProfile(from: $0)?.name.trimmedNilIfEmpty }
                    .first
            }
            let payload = CloudKitPayload(
                tasks:       t.compactMap { HouseholdTask(from: $0) },
                completions: c.compactMap { TaskCompletion(from: $0) },
                profiles:    decodedProfiles,
                inviterName: inviterName,
                personalTaskIDs: personalTaskIDs,
                recordIDs: Set((t + c).compactMap { UUID(uuidString: $0.recordID.recordName) }),
                formerMemberIDs: formerMemberIDs,
                supplyStock: Dictionary(s.compactMap(SupplyStockRecord.decode), uniquingKeysWith: { _, last in last })
            )
            logger.info("☁️ Pulled \(payload.tasks.count) tasks, \(payload.completions.count) completions, \(payload.profiles.count) profiles, \(payload.personalTaskIDs.count) personal task markers and \(payload.supplyStock.count) supply levels from \(household.zoneName, privacy: .private)")
            return payload
        } catch {
            logger.error("☁️ Pull failed: \(error.localizedDescription)")
            syncError = error.localizedDescription
            throw error
        }
    }

    /// Members whose profile was written by someone no longer in the share.
    /// A profile with no known creator is never treated as former.
    nonisolated static func formerMemberIDs(
        profiles: [(id: UUID, creator: String?)], acceptedUserRecordNames: Set<String>
    ) -> Set<UUID> {
        Set(profiles.compactMap { profile in
            guard let creator = profile.creator, !acceptedUserRecordNames.contains(creator) else { return nil }
            return profile.id
        })
    }

    /// Who has accepted `share`, by user record name, including the owner and
    /// this device's user. Nil when an accepted participant's identity isn't
    /// known, since their profiles can't be told apart from former members'.
    private static func acceptedUserRecordNames(of share: CKShare, household: Household) -> Set<String>? {
        var names: Set<String> = [CKCurrentUserDefaultName]
        if let owner = household.ownerUserRecordName { names.insert(owner) }
        for participant in share.participants where participant.acceptanceStatus == .accepted {
            guard let name = participant.userIdentity.userRecordID?.recordName else { return nil }
            names.insert(name)
        }
        return names
    }

    /// Whether `error` means this device can no longer reach a joined
    /// household's zone: the owner stopped sharing, deleted it, or removed
    /// this user.
    nonisolated static func meansAccessLost(_ error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        if error.code == .partialFailure {
            return error.partialErrorsByItemID?.values.contains(where: meansAccessLost) ?? false
        }
        return [.zoneNotFound, .userDeletedZone, .unknownItem, .permissionFailure].contains(error.code)
    }

    /// Every record in `household`'s zone: the cached copy, brought up to
    /// date with what changed since the last fetch. Without a token, or once
    /// CloudKit expires it, the zone is fetched in full and replaces the
    /// cache, so records deleted meanwhile drop out.
    private func fetchZone(of household: Household) async throws -> [CKRecord] {
        let db = recordDatabase(for: household)
        let zoneID = zoneID(for: household)
        let key = zoneKey(for: household)
        let cached = zoneCache.zone(key)
        var zone = cached
        var changedCount = 0
        var deletedCount = 0
        repeat {
            let page: CloudKitZoneChanges
            do {
                page = try await db.zoneChanges(in: zoneID, since: zone.token)
            } catch let error as CKError where error.code == .changeTokenExpired && zone.token != nil {
                logger.info("☁️ Change token expired for \(household.zoneName, privacy: .private); fetching the zone in full")
                zone = cached
                zone.reset()
                continue
            } catch {
                // A zone that is gone (deleted, or access removed) leaves
                // nothing worth keeping.
                if Self.meansAccessLost(error) { zoneCache.remove(key) }
                throw error
            }
            zone.apply(page)
            changedCount += page.changed.count
            deletedCount += page.deleted.count
            guard page.moreComing else { break }
        } while true
        // An unchanged zone keeps its saved copy; the old token still works.
        if changedCount + deletedCount > 0 || cached.token == nil {
            zoneCache.store(zone, for: key)
        }
        logger.info("☁️ Zone \(household.zoneName, privacy: .private): \(changedCount) changed, \(deletedCount) deleted since the last pull")
        return Array(zone.records.values)
    }

    private func fetchRecords(ofType type: String, from db: any CloudKitRecordDatabase, zoneID: CKRecordZone.ID) async throws -> [CKRecord] {
        let query = CKQuery(recordType: type, predicate: NSPredicate(value: true))
        var results: [CKRecord] = []
        var cursor: CKQueryOperation.Cursor? = nil

        repeat {
            let page = try await db.recordsPage(matching: query, in: zoneID, continuingFrom: cursor)
            results += page.records
            cursor = page.cursor
        } while cursor != nil

        return results
    }

    /// Completion records are copied into whichever household zone was active
    /// when a save occurred. When a task becomes personal, enumerate every
    /// known zone so old copies cannot remain visible to collaborators in a
    /// different household.
    private func purgePersonalCompletions(
        for personalTaskIDs: Set<UUID>,
        from households: [Household],
        excluding excludedHousehold: Household
    ) async -> Bool {
        guard !personalTaskIDs.isEmpty else { return true }

        let excludedZoneKey = zoneKey(for: excludedHousehold)
        var seenZoneKeys: Set<String> = []
        var succeeded = true
        for household in households {
            // An owned household without a share has no custom zone to query;
            // restricting the sweep avoids turning every ordinary local
            // household into a needless zone-not-found request.
            guard household.isCloudBacked else { continue }
            let key = zoneKey(for: household)
            guard key != excludedZoneKey, seenZoneKeys.insert(key).inserted else { continue }

            let db = recordDatabase(for: household)
            let zoneID = zoneID(for: household)
            do {
                let completionIDs = try await remoteCompletionIDs(
                    for: personalTaskIDs,
                    from: db,
                    zoneID: zoneID
                )
                guard !completionIDs.isEmpty else { continue }
                if !(await saveRecords([], deleting: completionIDs, in: db)) {
                    succeeded = false
                }
            } catch {
                if isMissingCloudKitObject(error) { continue }
                logger.error("☁️ Could not purge personal completions from \(household.zoneName, privacy: .private): \(error.localizedDescription)")
                syncError = error.localizedDescription
                succeeded = false
            }
        }
        return succeeded
    }

    private func remoteCompletionIDs(
        for personalTaskIDs: Set<UUID>,
        from db: any CloudKitRecordDatabase,
        zoneID: CKRecordZone.ID
    ) async throws -> [CKRecord.ID] {
        guard !personalTaskIDs.isEmpty else { return [] }
        let records = try await fetchRecords(ofType: RecordType.completion, from: db, zoneID: zoneID)
        return records.compactMap { record in
            guard let taskID = (record["taskId"] as? String).flatMap(UUID.init),
                  personalTaskIDs.contains(taskID) else { return nil }
            return record.recordID
        }
    }

    private func existingRecordIDs(
        ofType type: String,
        recordNames: Set<String>,
        from db: any CloudKitRecordDatabase,
        zoneID: CKRecordZone.ID
    ) async throws -> Set<CKRecord.ID> {
        guard !recordNames.isEmpty else { return [] }
        let records = try await fetchRecords(ofType: type, from: db, zoneID: zoneID)
        return Set(records.compactMap { record in
            recordNames.contains(record.recordID.recordName) ? record.recordID : nil
        })
    }

    // MARK: - Sharing (household invite)

    /// Returns a CKShare for the household's root record, creating one the
    /// first time and reusing it thereafter. Root record and share are
    /// always saved together — CloudKit requires both in the same operation.
    /// Only valid for households where `ownerIsCurrentUser == true`.
    func createOrFetchShare(for household: Household) async throws -> CKShare {
        guard isAvailable else {
            logger.error("☁️ createOrFetchShare called but isAvailable=false")
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }
        guard household.ownerIsCurrentUser else {
            throw CloudKitSyncError.shareCreationFailed(detail: "cannot share a household joined from someone else")
        }

        try await ensureOwnedZoneExists(for: household)

        let zone = CKRecordZone(zoneName: household.zoneName)
        let rootID = CKRecord.ID(recordName: RootRecordName.household, zoneID: zone.zoneID)
        logger.info("☁️ createOrFetchShare zone=\(household.zoneName, privacy: .private) rootID=\(rootID.recordName, privacy: .private)")

        // If the root already exists, it carries a reference to its share.
        // Pull the share through that reference rather than guessing IDs.
        if let existingRoot = try? await privateDB.record(for: rootID) {
            logger.info("☁️ Root record already exists")
            if let shareReference = existingRoot.share {
                if let existingShare = try? await privateDB.record(for: shareReference.recordID) as? CKShare {
                    let existingTitle = existingShare[CKShare.SystemFieldKey.title] as? String
                    if existingTitle != household.name {
                        existingShare[CKShare.SystemFieldKey.title] = household.name as CKRecordValue
                        let updatedShare = try await privateDB.save(existingShare)
                        guard let updatedShare = updatedShare as? CKShare else {
                            throw CloudKitSyncError.shareCreationFailed(detail: "updated share had an unexpected record type")
                        }
                        logger.info("☁️ Reusing household share with refreshed title")
                        return updatedShare
                    }
                    logger.info("☁️ Reusing household share")
                    return existingShare
                }
                logger.error("☁️ Root has share reference but fetching share failed")
            } else {
                logger.error("☁️ Root exists but has no share reference — prior partial save")
            }
        }

        // First-time setup: create the root record and its share atomically.
        let rootRecord = CKRecord(recordType: RecordType.householdRoot, recordID: rootID)
        rootRecord["title"] = household.name as CKRecordValue

        let share = CKShare(rootRecord: rootRecord)
        share[CKShare.SystemFieldKey.title] = household.name as CKRecordValue
        share.publicPermission = .none
        logger.info("☁️ Saving root + share atomically (share.recordID=\(share.recordID.recordName, privacy: .private))")

        // Use Apple's native async API directly — it returns per-record
        // Result values so we can surface the individual server error for
        // whichever record (root or share) fails. Our custom wrapper was
        // collapsing failures into a silent empty-success.
        let saveResults: [CKRecord.ID: Result<CKRecord, Error>]
        do {
            let results = try await privateDB.modifyRecords(
                saving: [rootRecord, share],
                deleting: [],
                savePolicy: .allKeys,      // new CKShare needs allKeys, not changedKeys
                atomically: true           // both-or-nothing, matches CloudKit's share rules
            )
            saveResults = results.saveResults
        } catch {
            let details = cloudKitErrorDetails(error)
            logger.error("☁️ modifyRecords top-level threw: \(details, privacy: .private)")
            logger.error("☁️ underlying: \(String(describing: error), privacy: .private)")
            throw CloudKitSyncError.shareCreationFailed(detail: details)
        }

        // Log every per-record result so we can see which one failed and why.
        var savedRecords: [CKRecord] = []
        var failures: [String] = []
        for (recordID, result) in saveResults {
            switch result {
            case .success(let record):
                savedRecords.append(record)
                logger.info("☁️ saved \(record.recordType, privacy: .private) id=\(recordID.recordName, privacy: .private)")
            case .failure(let error):
                let msg = "\(recordID.recordName): \(cloudKitErrorDetails(error))"
                failures.append(msg)
                logger.error("☁️ save failed for \(msg, privacy: .private) — \(String(describing: error), privacy: .private)")
            }
        }

        guard let savedShare = savedRecords.compactMap({ $0 as? CKShare }).first else {
            let typeList = savedRecords.map(\.recordType).joined(separator: ",")
            let failureList = failures.isEmpty ? "no per-record failures reported" : failures.joined(separator: " | ")
            throw CloudKitSyncError.shareCreationFailed(
                detail: "saved=[\(typeList)] failures=[\(failureList)]"
            )
        }
        logger.info("☁️ Created household share")
        return savedShare
    }

    /// Accept a CKShare invite. Returns the data needed to register a new
    /// joined household locally — caller is responsible for inserting the
    /// row into `householdIndex` (this layer doesn't know about it). The
    /// metadata's `share.recordID.zoneID` carries both the zoneName and the
    /// inviter's user record name, which together identify the shared zone
    /// against `sharedCloudDatabase` across app restarts.
    func acceptShare(from metadata: CKShare.Metadata) async throws -> HouseholdShareInfo {
        try Self.validateContainerIdentifier(metadata.containerIdentifier)
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }
        try await container.accept(metadata)
        let info = shareInfo(from: metadata)
        logger.info("☁️ Accepted household share")
        return info
    }

    func fetchShareMetadata(from url: URL) async throws -> CKShare.Metadata {
        guard let url = ShareAcceptance.validatedURL(url) else { throw CloudKitSyncError.invalidShareURL }
        await setup()
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }
        let metadata = try await container.shareMetadata(for: url)
        try Self.validateContainerIdentifier(metadata.containerIdentifier)
        return metadata
    }

    /// Read the household and owner identity embedded in share metadata
    /// without accepting it. First-launch onboarding uses this preview so a
    /// recipient can choose to create their own household before this app
    /// commits their CloudKit participation.
    func shareInfo(from metadata: CKShare.Metadata) -> HouseholdShareInfo {
        let zoneID = metadata.share.recordID.zoneID
        // CKShare title is set when the owner created the share. Fallback to
        // a generic name when missing — the joiner can rename later.
        let title = (metadata.share[CKShare.SystemFieldKey.title] as? String)?.nilIfEmpty
            ?? "Shared Household"
        let inviterName = metadata.ownerIdentity.nameComponents
            .map { PersonNameComponentsFormatter().string(from: $0) }
            .flatMap(\.trimmedNilIfEmpty)
        return HouseholdShareInfo(
            shareRecordName: metadata.share.recordID.recordName,
            zoneName: zoneID.zoneName,
            ownerUserRecordName: zoneID.ownerName,
            title: title,
            inviterName: inviterName
        )
    }

    // MARK: - Helpers

    /// Drops the cached copy of `household`'s zone, for a household that
    /// stops being backed by it.
    func forgetZoneCache(for household: Household) {
        zoneCache.remove(zoneKey(for: household))
    }

    private func zoneKey(for household: Household) -> String {
        let zoneID = zoneID(for: household)
        return "\(zoneID.ownerName)|\(zoneID.zoneName)"
    }

    private func database(for household: Household) -> CKDatabase {
        switch household.ownership {
        case .owned: privateDB
        case .joined: sharedDB
        }
    }

    /// Where `household`'s records are read and written.
    private func recordDatabase(for household: Household) -> any CloudKitRecordDatabase {
        guard let recordDatabases else { return database(for: household) }
        return switch household.ownership {
        case .owned: recordDatabases.owned
        case .joined: recordDatabases.joined
        }
    }

    /// Joined households embed the inviter's user record name so the zone
    /// resolves correctly in `sharedCloudDatabase`.
    private func zoneID(for household: Household) -> CKRecordZone.ID {
        switch household.ownership {
        case .owned:
            return CKRecordZone.ID(zoneName: household.zoneName)
        case .joined(let ownerUserRecordName, _):
            return CKRecordZone.ID(zoneName: household.zoneName, ownerName: ownerUserRecordName)
        }
    }

    /// The record itself is created lazily by `createOrFetchShare` — push
    /// records may dangle until then, which is fine.
    private func rootRecordID(for household: Household) -> CKRecord.ID {
        CKRecord.ID(recordName: RootRecordName.household, zoneID: zoneID(for: household))
    }

    private func isMissingCloudKitObject(_ error: Error) -> Bool {
        guard let cloudKitError = error as? CKError else { return false }
        return cloudKitError.code == .unknownItem || cloudKitError.code == .zoneNotFound
    }
}

/// Returned by `CloudKitSync.acceptShare` so `DataStore` can persist the new
/// joined household row with the zone identity needed to address it across
/// future app launches.
struct HouseholdShareInfo: Sendable {
    let shareRecordName: String
    let zoneName: String
    let ownerUserRecordName: String
    let title: String
    let inviterName: String?

    /// The stable id of this share's invitation.
    var invitationID: String { "\(ownerUserRecordName)|\(zoneName)|\(shareRecordName)" }
}

// MARK: - Payload

struct CloudKitPayload {
    let tasks: [HouseholdTask]
    let completions: [TaskCompletion]
    let profiles: [UserProfile]
    let inviterName: String?
    let personalTaskIDs: Set<UUID>
    /// Every task and completion record in the zone, decodable or not, from
    /// a complete fetch. A record this device saw before that is missing
    /// here was deleted. Nil when the payload isn't a full zone fetch.
    var recordIDs: Set<UUID>? = nil
    /// Members who left the share, or nil when the zone's share wasn't seen.
    var formerMemberIDs: Set<UUID>? = nil
    /// Shared supply levels, by supply name.
    var supplyStock: [String: SupplyStock] = [:]
}

// MARK: - Errors

enum CloudKitSyncError: Error, LocalizedError {
    case shareCreationFailed(underlying: Error? = nil, detail: String? = nil)
    case householdCleanupFailed(underlying: Error)
    case iCloudUnavailable(status: String)
    case invalidShareURL
    case invalidShareContainer

    var errorDescription: String? {
        switch self {
        case .shareCreationFailed(let underlying, let detail):
            if let detail { return "Share creation failed: \(detail)" }
            if let underlying { return "Share creation failed: \(underlying.localizedDescription)" }
            return "Share creation failed (no detail)"
        case .householdCleanupFailed(let underlying):
            return "Household cleanup failed: \(underlying.localizedDescription)"
        case .iCloudUnavailable(let status):
            return "iCloud not available (status: \(status))"
        case .invalidShareURL:
            return "This link is not an iCloud household invitation."
        case .invalidShareContainer:
            return "This invitation belongs to another app. Open an ADultingHD household invitation."
        }
    }

    /// The CloudKit error a share or cleanup failure wraps, if any.
    var underlyingCKError: CKError? {
        switch self {
        case .shareCreationFailed(let underlying, _):
            underlying as? CKError
        case .householdCleanupFailed(let underlying):
            underlying as? CKError
        default:
            nil
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }

    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
