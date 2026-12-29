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
    // "PersonalTaskTombstone" records written by older builds may remain
    // in a zone; nothing reads or writes them any more.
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

/// The record and zone calls household sync makes. `CKDatabase` provides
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

    /// What changed in `zoneID` since `token` (an archived
    /// `CKServerChangeToken`), or everything when `token` is nil.
    func zoneChanges(in zoneID: CKRecordZone.ID, since token: Data?) async throws -> CloudKitZoneChanges
    func record(for recordID: CKRecord.ID) async throws -> CKRecord
    func allRecordZones() async throws -> [CKRecordZone]
    func deleteRecordZone(withID zoneID: CKRecordZone.ID) async throws -> CKRecordZone.ID
}

extension CKDatabase: CloudKitRecordDatabase {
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

    /// Test substitutes for the private and shared databases' record and
    /// zone I/O.
    private let recordDatabases: (owned: any CloudKitRecordDatabase, joined: any CloudKitRecordDatabase)?
    private let recordAuthorship: (CKRecord) -> (creator: String?, lastModifier: String?)
    private var currentUserRecordName: String?
    private let zoneCache: CloudKitZoneCache
    private let usesSystemCloudKit: Bool

    private init(usesSystemCloudKit: Bool = true) {
        self.usesSystemCloudKit = usesSystemCloudKit
        recordDatabases = nil
        recordAuthorship = Self.systemRecordAuthorship
        currentUserRecordName = nil
        zoneCache = CloudKitZoneCache(directory: usesSystemCloudKit ? CloudKitZoneCache.defaultDirectory : nil)
    }

    #if DEBUG
    static func makeOfflineFixture() -> CloudKitSync {
        CloudKitSync(usesSystemCloudKit: false)
    }
    #endif

    /// A sync client whose record and zone I/O goes to `owned` (households
    /// this user owns) and `joined` (households shared with them), marked
    /// available. Creating shares still uses the real container;
    /// subscriptions are skipped.
    /// The zone cache stays in memory unless `zoneCacheDirectory` is given.
    init(
        owned: any CloudKitRecordDatabase,
        joined: any CloudKitRecordDatabase,
        zoneCacheDirectory: URL? = nil,
        recordAuthorship: @escaping (CKRecord) -> (creator: String?, lastModifier: String?) = CloudKitSync.systemRecordAuthorship,
        currentUserRecordName: String? = nil
    ) {
        usesSystemCloudKit = true
        recordDatabases = (owned, joined)
        self.recordAuthorship = recordAuthorship
        self.currentUserRecordName = currentUserRecordName
        zoneCache = CloudKitZoneCache(directory: zoneCacheDirectory)
        isAvailable = true
    }

    // MARK: - Setup

    func setup() async {
        guard recordDatabases == nil else { return }
        guard usesSystemCloudKit else {
            syncError = "Household sharing is unavailable in this preview."
            return
        }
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
            currentUserRecordName = try? await container.userRecordID().recordName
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
        // Test substitutes cover record and zone I/O only.
        guard isAvailable, recordDatabases == nil else { return }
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
                if try await hasCloudZone(for: household) {
                    do {
                        _ = try await recordDatabase(for: household).deleteRecordZone(withID: zoneID(for: household))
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

    /// Whether an owned household's zone exists, shared or not. Stop Sharing
    /// removes the share and leaves the zone and every record in it.
    func hasCloudZone(for household: Household) async throws -> Bool {
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }
        guard household.ownerIsCurrentUser else { return false }
        let zones = try await recordDatabase(for: household).allRecordZones()
        return zones.contains { $0.zoneID.zoneName == household.zoneName }
    }

    /// Whether anyone may be holding an invitation to an owned household:
    /// its share has someone besides the owner (invited or joined), or
    /// anyone with the link can open it. The share is found through the root
    /// record, since `shareRecordName` can be stale or missing. False only
    /// when the zone, root or share reference is definitely absent; throws
    /// when CloudKit can't tell.
    func ownedShareHasParticipants(for household: Household) async throws -> Bool {
        guard try await hasCloudZone(for: household) else { return false }
        let db = recordDatabase(for: household)
        let root: CKRecord
        do {
            root = try await db.record(for: rootRecordID(for: household))
        } catch {
            guard isMissingCloudKitObject(error) else { throw error }
            return false
        }
        guard let reference = root.share else { return false }
        guard let share = try await db.record(for: reference.recordID) as? CKShare else {
            throw CloudKitSyncError.shareCreationFailed(detail: "the household share could not be read")
        }
        // Participants are invited by name, so the app never makes a public
        // link; one made elsewhere may already have been sent.
        return share.publicPermission != .none || share.participants.contains { $0.role != .owner }
    }

    // MARK: - Push (local → CloudKit)

    /// Saves changed shared tasks and returns the ids that landed. A personal
    /// task never goes to the zone: making one personal deletes its record
    /// instead (`queueDeletion`).
    func pushTasks(_ tasks: [HouseholdTask], household: Household) async -> Set<UUID> {
        guard isAvailable else { return [] }
        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let records = tasks.filter { !$0.isPersonal }.map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
        return Self.uuids(await saveRecords(records, in: recordDatabase(for: household)))
    }

    /// Returns whether the profile landed.
    func pushProfile(_ profile: UserProfile, household: Household) async -> Bool {
        guard isAvailable else { return false }
        let record = profile.toCKRecord(zoneID: zoneID(for: household), parentRecordID: rootRecordID(for: household))
        return await !saveRecords([record], in: recordDatabase(for: household)).isEmpty
    }

    /// Delete task, completion, and supply-stock records in one request, and
    /// return the ones that landed.
    func deleteRecords(
        _ ids: Set<UUID>,
        supplyNames: Set<String> = [],
        household: Household
    ) async -> (ids: Set<UUID>, supplyNames: Set<String>) {
        guard isAvailable else { return ([], []) }
        let zoneID = zoneID(for: household)
        let recordIDs = ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID) }
            + supplyNames.map { SupplyStockRecord.recordID(for: $0, zoneID: zoneID) }
        let landed = await saveRecords([], deleting: recordIDs, in: recordDatabase(for: household))
        return (Self.uuids(landed), Self.names(in: supplyNames, landed: landed, zoneID: zoneID))
    }

    /// Changed supply levels in one batched request. Returns the names that
    /// landed.
    func pushSupplyStock(_ stock: [String: SupplyStock], household: Household) async -> Set<String> {
        guard isAvailable else { return [] }
        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let records = SupplyStockRecord.records(stock, zoneID: zoneID, parentRecordID: rootID)
        let landed = await saveRecords(records, in: recordDatabase(for: household))
        return Self.names(in: Set(stock.keys), landed: landed, zoneID: zoneID)
    }

    /// New completions in one batched request. Returns the ids that landed.
    func pushCompletions(_ completions: [TaskCompletion], household: Household) async -> Set<UUID> {
        guard isAvailable else { return [] }
        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let records = completions.map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
        return Self.uuids(await saveRecords(records, in: recordDatabase(for: household)))
    }

    /// The task and completion ids among `recordIDs`, whose record names they are.
    private static func uuids(_ recordIDs: Set<CKRecord.ID>) -> Set<UUID> {
        Set(recordIDs.compactMap { UUID(uuidString: $0.recordName) })
    }

    private static func names(in supplies: Set<String>, landed: Set<CKRecord.ID>, zoneID: CKRecordZone.ID) -> Set<String> {
        supplies.filter { landed.contains(SupplyStockRecord.recordID(for: $0, zoneID: zoneID)) }
    }

    /// Upload every record a newly invited participant needs before the share
    /// sheet is presented. Unlike ordinary best-effort sync, this path is
    /// fail-closed: every per-record result must succeed or invite preparation
    /// throws and the user can retry without sending an incomplete household.
    /// `deleting` lists task and completion ids, and `deletingSupplies` lists
    /// personal-only supply names, that must not be in the zone: a household
    /// shared before may still hold their records. A record already gone
    /// counts as deleted.
    func uploadInitialShareSnapshot(
        tasks: [HouseholdTask],
        profile: UserProfile,
        completions: [TaskCompletion],
        supplyStock: [String: SupplyStock] = [:],
        deleting deletedIDs: Set<UUID> = [],
        deletingSupplies deletedSupplyNames: Set<String> = [],
        skipping confirmedTaskIDs: Set<UUID> = [],
        household: Household
    ) async throws {
        guard isAvailable else {
            throw CloudKitSyncError.iCloudUnavailable(status: syncError ?? "unknown")
        }

        let zoneID = zoneID(for: household)
        let rootID = rootRecordID(for: household)
        let db = recordDatabase(for: household)
        // Personal tasks, their completions, and supplies not referenced by
        // any shared task stay on the user's devices and are not part of the
        // snapshot a new participant receives.
        let sharedTasks = tasks.filter { !$0.isPersonal }
        let existingZoneRecords: [CKRecord]
        do {
            existingZoneRecords = try await fetchZone(of: household)
        } catch {
            let details = cloudKitErrorDetails(error)
            syncError = details
            throw CloudKitSyncError.shareCreationFailed(detail: "initial household upload failed: \(details)")
        }
        // Keep supplies referenced by either the snapshot's shared tasks or
        // shared tasks already in the zone (e.g. added by another participant
        // before this device pulled) that aren't being deleted or replaced.
        let savedTaskIDs = Set(sharedTasks.map(\.id))
        let survivingZoneSharedTasks = existingZoneRecords
            .filter { $0.recordType == RecordType.task }
            .compactMap { HouseholdTask(from: $0) }
            .filter { !$0.isPersonal && !deletedIDs.contains($0.id) && !savedTaskIDs.contains($0.id) }
        let effectiveSharedSupplies = DataStore.sharedSupplyNames(in: sharedTasks + survivingZoneSharedTasks)
        let sharedSupplyRecordIDs = Set(
            effectiveSharedSupplies.map { SupplyStockRecord.recordID(for: $0, zoneID: zoneID) }
        )
        let staleZoneSupplyRecordIDs = existingZoneRecords
            .filter { $0.recordType == RecordType.supplyStock && !sharedSupplyRecordIDs.contains($0.recordID) }
            .map(\.recordID)
        let shareableSupplyStock = DataStore.shareableSupplyStock(supplyStock, for: sharedTasks)
        let records = sharedTasks.filter { !confirmedTaskIDs.contains($0.id) }
            .map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
            + completions.filter { !$0.isPersonal }.map { $0.toCKRecord(zoneID: zoneID, parentRecordID: rootID) }
            + SupplyStockRecord.records(shareableSupplyStock, zoneID: zoneID, parentRecordID: rootID)
            // Other members' cached profiles may be stale. Only their own
            // devices can authoritatively publish their profile changes.
            + [profile.toCKRecord(zoneID: zoneID, parentRecordID: rootID)]
        let recordsToDelete = Array(Set(
            deletedIDs.map { CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID) }
                + deletedSupplyNames.subtracting(effectiveSharedSupplies)
                    .map { SupplyStockRecord.recordID(for: $0, zoneID: zoneID) }
                + staleZoneSupplyRecordIDs
        ))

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
        logger.info("☁️ Initial share snapshot uploaded: \(records.count) records")
    }

    /// One `modifyRecords` call. When CloudKit fails the batch atomically,
    /// retries each record alone so the real rejection surfaces. Returns what
    /// failed, by record, with why; throws only a request-level error.
    private func modify(
        saving saves: [CKRecord],
        deleting deletes: [CKRecord.ID],
        savePolicy: CKModifyRecordsOperation.RecordSavePolicy,
        in db: any CloudKitRecordDatabase
    ) async throws -> [CKRecord.ID: String] {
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
    /// record omits. Returns the records that landed, and records any failure
    /// in `syncError`. A rejected record doesn't hold back later batches, but
    /// a failed request, or a batch where nothing landed, does: more requests
    /// would likely fail too.
    private func saveRecords(
        _ records: [CKRecord], deleting recordIDs: [CKRecord.ID] = [], in db: any CloudKitRecordDatabase
    ) async -> Set<CKRecord.ID> {
        var landed: Set<CKRecord.ID> = []
        var failures: [String] = []
        let batchLimit = 200
        var saveOffset = 0
        var deleteOffset = 0

        while saveOffset < records.count || deleteOffset < recordIDs.count {
            let deletesInBatch = min(batchLimit, recordIDs.count - deleteOffset)
            let savesInBatch = min(batchLimit - deletesInBatch, records.count - saveOffset)
            let saves = Array(records[saveOffset..<(saveOffset + savesInBatch)])
            let deletes = Array(recordIDs[deleteOffset..<(deleteOffset + deletesInBatch)])
            let rejected: [CKRecord.ID: String]
            do {
                rejected = try await modify(saving: saves, deleting: deletes, savePolicy: .changedKeys, in: db)
            } catch {
                let details = cloudKitErrorDetails(error)
                logger.error("☁️ Push failed: \(details)")
                syncError = details
                return landed
            }
            let landedInBatch = Set(saves.map(\.recordID) + deletes).subtracting(rejected.keys)
            landed.formUnion(landedInBatch)
            failures += rejected.values
            if landedInBatch.isEmpty { break }
            saveOffset += savesInBatch
            deleteOffset += deletesInBatch
        }

        if !failures.isEmpty {
            let detail = "CloudKit task sync failed: \(failures.sorted().joined(separator: " | "))"
            logger.error("☁️ Push failed: \(detail)")
            syncError = detail
        }
        logger.info("☁️ Saved or deleted \(landed.count) of \(records.count + recordIDs.count) records")
        return landed
    }

    /// One batch that must land in full (the initial share upload), saved
    /// with every key. Throws `shareCreationFailed` on any failure.
    private func saveRequiredRecords(
        _ records: [CKRecord],
        deleting recordIDs: [CKRecord.ID] = [],
        in db: any CloudKitRecordDatabase
    ) async throws {
        guard !records.isEmpty || !recordIDs.isEmpty else { return }
        let failures: [CKRecord.ID: String]
        do {
            failures = try await modify(saving: records, deleting: recordIDs, savePolicy: .allKeys, in: db)
        } catch {
            let details = cloudKitErrorDetails(error)
            syncError = details
            throw CloudKitSyncError.shareCreationFailed(detail: "initial household upload failed: \(details)")
        }
        guard failures.isEmpty else {
            let detail = "initial household upload failed: \(failures.values.sorted().joined(separator: " | "))"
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
    ) async -> [CKRecord.ID: String] {
        var failures: [CKRecord.ID: String] = [:]
        for record in records {
            do {
                let results = try await db.modifyRecords(
                    saving: [record],
                    deleting: [],
                    savePolicy: savePolicy,
                    atomically: false
                )
                failures.merge(recordFailureDetails(
                    saving: [record],
                    deleting: [],
                    saveResults: results.saveResults,
                    deleteResults: results.deleteResults
                )) { first, _ in first }
            } catch {
                failures[record.recordID] = "save \(record.recordID.recordName): \(cloudKitErrorDetails(error))"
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
                failures.merge(recordFailureDetails(
                    saving: [],
                    deleting: [recordID],
                    saveResults: results.saveResults,
                    deleteResults: results.deleteResults
                )) { first, _ in first }
            } catch {
                failures[recordID] = "delete \(recordID.recordName): \(cloudKitErrorDetails(error))"
            }
        }
        return failures
    }

    private func recordFailureDetails(
        saving records: [CKRecord],
        deleting recordIDs: [CKRecord.ID],
        saveResults: [CKRecord.ID: Result<CKRecord, Error>],
        deleteResults: [CKRecord.ID: Result<Void, Error>]
    ) -> [CKRecord.ID: String] {
        var failures: [CKRecord.ID: String] = [:]
        for record in records {
            guard let result = saveResults[record.recordID] else {
                failures[record.recordID] = "save \(record.recordID.recordName): no result returned"
                continue
            }
            if case .failure(let error) = result {
                failures[record.recordID] = "save \(record.recordID.recordName): \(cloudKitErrorDetails(error))"
            }
        }
        for recordID in recordIDs {
            guard let result = deleteResults[recordID] else {
                failures[recordID] = "delete \(recordID.recordName): no result returned"
                continue
            }
            // A record that's already gone is already deleted.
            if case .failure(let error) = result, !isMissingCloudKitObject(error) {
                failures[recordID] = "delete \(recordID.recordName): \(cloudKitErrorDetails(error))"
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
            if currentUserRecordName == nil, recordDatabases == nil, usesSystemCloudKit {
                currentUserRecordName = try? await container.userRecordID().recordName
            }
            let currentUser = currentUserRecordName
            let normalizeUser: (String?) -> String? = { name in
                guard let name else { return nil }
                if let currentUser, name == currentUser { return CKCurrentUserDefaultName }
                return name
            }
            let zone = Dictionary(grouping: try await fetchZone(of: household), by: \.recordType)
            let t = zone[RecordType.task] ?? []
            let c = zone[RecordType.completion] ?? []
            let p = zone[RecordType.profile] ?? []
            let s = zone[RecordType.supplyStock] ?? []
            let profilePairs = p.compactMap { record in
                UserProfile(from: record).map { (profile: $0, creator: normalizeUser(recordAuthorship(record).creator)) }
            }
            let decodedProfiles = profilePairs.map(\.profile)
            let profileCreators = Dictionary(
                profilePairs.compactMap { pair in pair.creator.map { (pair.profile.id, $0) } },
                uniquingKeysWith: { first, _ in first }
            )
            let formerMemberIDs = zone[CKRecord.SystemType.share]?.lazy.compactMap { $0 as? CKShare }.first
                .flatMap { Self.acceptedUserRecordNames(of: $0, household: household, currentUserRecordName: currentUser) }
                .map { accepted in
                    Self.formerMemberIDs(profiles: profilePairs.map { ($0.profile.id, $0.creator) }, acceptedUserRecordNames: accepted)
                }
            let inviterName = household.ownerUserRecordName.flatMap { ownerRecordName in
                let normalizedOwner = normalizeUser(ownerRecordName)
                return profilePairs.lazy
                    .filter { $0.creator == normalizedOwner }
                    .compactMap { $0.profile.name.trimmedNilIfEmpty }
                    .first
            }
            var otherUserCreatedCompletionIDs: Set<UUID> = []
            var otherUserModifiedCompletionIDs: Set<UUID> = []
            var completionAuthorship: [UUID: CloudKitPayload.RecordAuthorship] = [:]
            let decodedCompletions = c.compactMap { record -> TaskCompletion? in
                // Record authorship by record ID even if decoding fails so
                // previously cached spoofs can still be evicted.
                if let id = UUID(uuidString: record.recordID.recordName) {
                    let authorship = recordAuthorship(record)
                    let creator = normalizeUser(authorship.creator)
                    let lastModifier = normalizeUser(authorship.lastModifier)
                    if creator != nil || lastModifier != nil {
                        completionAuthorship[id] = .init(
                            creator: creator,
                            lastModifier: lastModifier
                        )
                    }
                    if Self.isOtherCloudKitUser(creator, currentUserRecordName: currentUser) {
                        otherUserCreatedCompletionIDs.insert(id)
                    }
                    if Self.isOtherCloudKitUser(lastModifier, currentUserRecordName: currentUser) {
                        otherUserModifiedCompletionIDs.insert(id)
                    }
                }
                return TaskCompletion(from: record)
            }
            let payload = CloudKitPayload(
                tasks:       t.compactMap { HouseholdTask(from: $0) },
                completions: decodedCompletions,
                profiles:    decodedProfiles,
                inviterName: inviterName,
                recordIDs: Set((t + c).compactMap { UUID(uuidString: $0.recordID.recordName) }),
                formerMemberIDs: formerMemberIDs,
                supplyStock: Dictionary(s.compactMap(SupplyStockRecord.decode), uniquingKeysWith: { _, last in last }),
                otherUserCreatedCompletionIDs: otherUserCreatedCompletionIDs,
                otherUserModifiedCompletionIDs: otherUserModifiedCompletionIDs,
                profileCreators: profileCreators,
                completionAuthorship: completionAuthorship
            )
            logger.info("☁️ Pulled \(payload.tasks.count) tasks, \(payload.completions.count) completions, \(payload.profiles.count) profiles and \(payload.supplyStock.count) supply levels from \(household.zoneName, privacy: .private)")
            return payload
        } catch {
            logger.error("☁️ Pull failed: \(error.localizedDescription)")
            syncError = error.localizedDescription
            throw error
        }
    }

    private nonisolated static func systemRecordAuthorship(_ record: CKRecord) -> (creator: String?, lastModifier: String?) {
        (record.creatorUserRecordID?.recordName, record.lastModifiedUserRecordID?.recordName)
    }

    /// Whether a user record name identifies a CloudKit user other than the
    /// current signed-in user. Nil metadata (e.g. unsaved in-memory records in
    /// unit tests) is not flagged.
    nonisolated static func isOtherCloudKitUser(
        _ userRecordName: String?,
        currentUserRecordName: String? = nil
    ) -> Bool {
        guard let userRecordName else { return false }
        if userRecordName == CKCurrentUserDefaultName { return false }
        if let currentUserRecordName, userRecordName == currentUserRecordName { return false }
        return true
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
    private static func acceptedUserRecordNames(
        of share: CKShare,
        household: Household,
        currentUserRecordName: String? = nil
    ) -> Set<String>? {
        var names: Set<String> = [CKCurrentUserDefaultName]
        if let currentUserRecordName { names.insert(currentUserRecordName) }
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
        _ = try await container.accept(metadata)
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

    /// Drops the cached zones of every household not in `households`.
    func forgetZoneCaches(except households: [Household]) {
        zoneCache.removeAll(except: Set(households.map(zoneKey)))
    }

    /// Drops every cached zone copy (in memory and on disk).
    func forgetAllZoneCaches() {
        zoneCache.removeAll()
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
    struct RecordAuthorship: Equatable {
        let creator: String?
        let lastModifier: String?
    }

    let tasks: [HouseholdTask]
    let completions: [TaskCompletion]
    let profiles: [UserProfile]
    let inviterName: String?
    /// Every task and completion record in the zone, decodable or not, from
    /// a complete fetch. A record this device saw before that is missing
    /// here was deleted. Nil when the payload isn't a full zone fetch.
    var recordIDs: Set<UUID>? = nil
    /// Members who left the share, or nil when the zone's share wasn't seen.
    var formerMemberIDs: Set<UUID>? = nil
    /// Shared supply levels, by supply name.
    var supplyStock: [String: SupplyStock] = [:]
    /// Completion IDs created by a different CloudKit user.
    var otherUserCreatedCompletionIDs: Set<UUID> = []
    /// Completion IDs last modified by a different CloudKit user.
    var otherUserModifiedCompletionIDs: Set<UUID> = []
    /// Known CloudKit creator user record name for each pulled `MemberProfile`.
    var profileCreators: [UUID: String] = [:]
    /// CloudKit creator and last-modifier user record names for pulled completions.
    var completionAuthorship: [UUID: RecordAuthorship] = [:]

    /// Whether a completion record was created or last modified by another CloudKit user.
    func isOtherUserCompletion(_ id: UUID) -> Bool {
        otherUserCreatedCompletionIDs.contains(id) || otherUserModifiedCompletionIDs.contains(id)
    }

    /// Whether a remote completion's CloudKit authorship contradicts the
    /// profile it claims to belong to (for either the current user or any
    /// other household member whose `MemberProfile` has a known creator).
    func hasSpoofedAuthorship(
        for completion: TaskCompletion,
        currentProfileID: UUID,
        creatorOnly: Bool = false
    ) -> Bool {
        if completion.isBy(currentProfileID) {
            return creatorOnly
                ? otherUserCreatedCompletionIDs.contains(completion.id)
                : isOtherUserCompletion(completion.id)
        }
        guard let authorship = completionAuthorship[completion.id] else {
            return false
        }
        // A legitimate completion is never modified by a different CloudKit user
        // than its creator, even if the claimed MemberProfile is not yet loaded.
        if !creatorOnly,
           let creator = authorship.creator,
           let modifier = authorship.lastModifier,
           creator != modifier {
            return true
        }
        guard let claimedProfileID = completion.profileId,
              let expectedCreator = profileCreators[claimedProfileID] else {
            return false
        }
        if let creator = authorship.creator, creator != expectedCreator {
            return true
        }
        if !creatorOnly, let modifier = authorship.lastModifier, modifier != expectedCreator {
            return true
        }
        return false
    }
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
