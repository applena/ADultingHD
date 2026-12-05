import CloudKit
import XCTest
@testable import ADultingHD

/// Who is still in a shared household, and what happens when this user
/// loses access to one they joined.
@MainActor
final class CloudKitMembershipTests: XCTestCase {
    func testMembersWhoseCreatorLeftTheShareAreFormer() {
        let stayed = UUID(), left = UUID(), unknown = UUID()
        let former = CloudKitSync.formerMemberIDs(
            profiles: [(stayed, "_bea"), (left, "_cal"), (unknown, nil)],
            acceptedUserRecordNames: ["_bea", CKCurrentUserDefaultName]
        )
        XCTAssertEqual(former, [left], "A profile with no known creator is kept")
    }

    func testLostAccessErrorsAreRecognized() {
        XCTAssertTrue(CloudKitSync.meansAccessLost(CKError(.zoneNotFound)))
        XCTAssertTrue(CloudKitSync.meansAccessLost(CKError(.permissionFailure)))
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["zone": CKError(.userDeletedZone)]])
        XCTAssertTrue(CloudKitSync.meansAccessLost(partial))
        XCTAssertFalse(CloudKitSync.meansAccessLost(CKError(.networkUnavailable)))
        XCTAssertFalse(CloudKitSync.meansAccessLost(URLError(.notConnectedToInternet)))
    }

    func testFormerMembersLeaveCurrentListsButKeepTheirHistory() {
        let me = UserProfile()
        var gone = UserProfile()
        gone.name = "Cal"
        var household = Household.newLocal(name: "Home", members: [me, gone])
        household.formerMemberIDs = [gone.id]

        XCTAssertEqual(household.currentMembers.map(\.id), [me.id])
        XCTAssertEqual(household.members.count, 2)

        let decoded = try? JSONDecoder().decode(Household.self, from: JSONEncoder().encode(household))
        XCTAssertEqual(decoded?.formerMemberIDs, [gone.id])
    }

    func testAPrivateCopyKeepsTasksThatWerePrivateInTheShare() {
        let journal = UUID()
        var household = Household.newJoined(name: "Friends", members: [], zoneName: "zone", ownerUserRecordName: "_owner")
        household.cloudPersonalTaskIDs = [journal]

        household.detachFromCloud()

        XCTAssertTrue(household.ownerIsCurrentUser)
        XCTAssertFalse(household.isCloudBacked)
        XCTAssertEqual(household.allPrivateTaskIDs, [journal])
        XCTAssertNotEqual(household.zoneName, "zone")
    }

    func testTheShareSurvivesTheZoneCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let database = FakeRecordDatabase()
        var household = Household.newLocal(name: "Shared", members: [])
        household.shareRecordName = "cloudkit.share"
        let zoneID = CKRecordZone.ID(zoneName: household.zoneName)
        let root = CKRecord(recordType: RecordType.householdRoot, recordID: CKRecord.ID(recordName: "household-root", zoneID: zoneID))
        database.stored[CKRecord.SystemType.share] = [CKShare(rootRecord: root)]
        _ = try await CloudKitSync(owned: database, joined: FakeRecordDatabase(), zoneCacheDirectory: directory)
            .pullAllRequired(for: household)

        let payload = try await CloudKitSync(owned: database, joined: FakeRecordDatabase(), zoneCacheDirectory: directory)
            .pullAllRequired(for: household)

        XCTAssertEqual(database.zoneFetches.last?.changed, [], "The cache loaded, so only changes were asked for")
        XCTAssertEqual(payload.formerMemberIDs, [], "The cached share still answers who is in the household")
    }

    func testLosingAccessToAJoinedHouseholdOffersAPrivateCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let files = TaskStore(directory: root)
        let defaults = TestFixtures.defaults
        let sharingWasEnabled = defaults.bool(forKey: PrefKey.householdSharingEnabled)
        defaults.set(true, forKey: PrefKey.householdSharingEnabled)
        addTeardownBlock { defaults.set(sharingWasEnabled, forKey: PrefKey.householdSharingEnabled) }

        let setup = DataStore.isolated(store: files)
        await setup.load()
        let loaded = await files.loadHouseholdIndex()
        var index = try XCTUnwrap(loaded)
        let joined = Household.newJoined(name: "Friends", members: [], zoneName: "zone", ownerUserRecordName: "_owner")
        index.households.append(joined)
        index.activeHouseholdId = joined.id
        await files.saveHouseholdIndex(index)

        let joinedDatabase = FakeRecordDatabase()
        joinedDatabase.zoneError = CKError(.zoneNotFound)
        let data = DataStore.isolated(store: files, ckSync: CloudKitSync(owned: FakeRecordDatabase(), joined: joinedDatabase))
        await data.load()
        await data.addCustomTask(HouseholdTask(
            id: UUID(), name: "Dishes", description: "", room: "Kitchen",
            frequency: .daily, estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        ))

        let pulled = await data.pullFromCloudKit()
        XCTAssertFalse(pulled)
        XCTAssertTrue(data.activeHouseholdLostAccess)
        XCTAssertNotNil(data.activeSyncProblemMessage)

        await data.keepPrivateCopy(of: joined.id)
        XCTAssertFalse(data.activeHouseholdLostAccess)
        XCTAssertTrue(data.activeHousehold.ownerIsCurrentUser)
        XCTAssertFalse(data.activeHousehold.isCloudBacked)
        XCTAssertEqual(data.tasks.map(\.name), ["Dishes"], "Its chores stay")
        XCTAssertNil(data.activeSyncProblemMessage)
    }
}
