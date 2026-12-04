import XCTest
@testable import ADultingHD

final class CloudKitLifecycleTests: XCTestCase {

    func testRemoteChangeDuringWriteWindowIsDeferredNotDropped() {
        XCTAssertNil(ICloudMonitor.reloadDeferral(sinceLastWrite: 6, window: 5))
        let wait = ICloudMonitor.reloadDeferral(sinceLastWrite: 1, window: 5)
        XCTAssertNotNil(wait)
        XCTAssertGreaterThan(wait ?? 0, 4)
    }

    func testOnlyCloudBackedHouseholdsAreSyncTargets() {
        let unshared = Household.newLocal(name: "Mine", members: [])
        var owned = Household.newLocal(name: "Shared", members: [])
        owned.shareRecordName = "cloudkit.share"
        let joined = Household.newJoined(name: "Theirs", members: [], zoneName: "zone", ownerUserRecordName: "_owner")
        let households = [unshared, owned, joined]

        func target(_ household: Household, sharing: Bool = true, available: Bool = true) -> UUID? {
            DataStore.cloudKitSyncTarget(
                for: household.id, in: households, sharingEnabled: sharing, cloudKitAvailable: available
            )?.id
        }

        // Another household being shared must not pull this one into sync.
        XCTAssertNil(target(unshared))
        XCTAssertEqual(target(owned), owned.id)
        XCTAssertEqual(target(joined), joined.id)
        XCTAssertNil(target(owned, sharing: false))
        XCTAssertNil(target(joined, available: false))
        XCTAssertNil(DataStore.cloudKitSyncTarget(for: UUID(), in: households, sharingEnabled: true, cloudKitAvailable: true))
    }

    func testNewLocalHouseholdsUseDistinctCloudKitZones() {
        let firstID = UUID()
        let secondID = UUID()
        let first = Household.newLocal(id: firstID, name: "First", members: [])
        let second = Household.newLocal(id: secondID, name: "Second", members: [])

        XCTAssertEqual(first.zoneName, ZoneName.uniqueHousehold(for: firstID))
        XCTAssertEqual(second.zoneName, ZoneName.uniqueHousehold(for: secondID))
        XCTAssertNotEqual(first.zoneName, second.zoneName)
        XCTAssertNotEqual(first.zoneName, ZoneName.household)
    }

    func testLegacyCloudKitZoneRequiresExplicitMigrationOptIn() {
        let household = Household.newLocal(
            id: UUID(),
            name: "Migrated",
            members: [],
            zoneName: ZoneName.household
        )

        XCTAssertEqual(household.zoneName, ZoneName.household)
    }

    func testShareRecordNamePersistsForCleanup() throws {
        var household = Household.newLocal(name: "Shared", members: [])
        household.shareRecordName = "cloudkit.share.record"
        let personalTaskID = UUID()
        let releasedTaskID = UUID()
        let cloudTaskID = UUID()
        household.personalTaskIDs = [personalTaskID]
        household.cloudPersonalTaskIDs = [cloudTaskID]
        household.pendingPersonalTaskReleases = [releasedTaskID]

        let encoded = try JSONEncoder().encode(household)
        let decoded = try JSONDecoder().decode(Household.self, from: encoded)

        XCTAssertEqual(decoded.shareRecordName, household.shareRecordName)
        XCTAssertEqual(decoded.zoneName, household.zoneName)
        XCTAssertEqual(decoded.personalTaskIDs, Set([personalTaskID]))
        XCTAssertEqual(decoded.cloudPersonalTaskIDs, Set([cloudTaskID]))
        XCTAssertEqual(decoded.pendingPersonalTaskReleases, Set([releasedTaskID]))
    }

    func testJoinedHouseholdPersistsInviterName() throws {
        let household = Household.newJoined(
            name: "Maple House",
            members: [],
            zoneName: "Household-owner-zone",
            ownerUserRecordName: "owner",
            inviterName: "Alex"
        )

        let encoded = try JSONEncoder().encode(household)
        let decoded = try JSONDecoder().decode(Household.self, from: encoded)
        let legacyFields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])

        XCTAssertEqual(decoded.inviterName, "Alex")
        XCTAssertEqual(
            decoded.ownership,
            .joined(ownerUserRecordName: "owner", inviterName: "Alex")
        )
        XCTAssertEqual(legacyFields["ownerIsCurrentUser"] as? Bool, false)
        XCTAssertEqual(legacyFields["ownerUserRecordName"] as? String, "owner")
        XCTAssertEqual(legacyFields["inviterName"] as? String, "Alex")
    }

    func testJoinedHouseholdDecodesLegacyPayloadWithoutInviterName() throws {
        let id = UUID()
        let legacyPayload = Data("""
        {
          "id": "\(id.uuidString)",
          "name": "Maple House",
          "createdAt": 0,
          "members": [],
          "ownerIsCurrentUser": false,
          "zoneName": "Household-owner-zone",
          "ownerUserRecordName": "owner"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(Household.self, from: legacyPayload)

        XCTAssertNil(decoded.inviterName)
        XCTAssertFalse(decoded.ownerIsCurrentUser)
        XCTAssertEqual(decoded.ownerUserRecordName, "owner")
        XCTAssertTrue(decoded.personalTaskIDs.isEmpty)
        XCTAssertTrue(decoded.cloudPersonalTaskIDs.isEmpty)
        XCTAssertTrue(decoded.pendingPersonalTaskReleases.isEmpty)
    }

    func testHouseholdIndexPersistsOrphanedPersonalTaskIDs() throws {
        let taskID = UUID()
        let household = Household.newLocal(name: "Maple House", members: [])
        let index = HouseholdIndex(
            households: [household],
            activeHouseholdId: household.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion,
            orphanedPersonalTaskIDs: [taskID]
        )

        let encoded = try JSONEncoder().encode(index)
        let decoded = try JSONDecoder().decode(HouseholdIndex.self, from: encoded)

        XCTAssertEqual(decoded.orphanedPersonalTaskIDs, [taskID])
    }

    func testHouseholdIndexDecodesWithoutOrphanedPersonalTaskIDs() throws {
        let household = Household.newLocal(name: "Maple House", members: [])
        let householdObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(household)) as? [String: Any]
        )
        let legacyPayload = try JSONSerialization.data(withJSONObject: [
            "households": [householdObject],
            "activeHouseholdId": household.id.uuidString,
            "schemaVersion": 4
        ])

        let decoded = try JSONDecoder().decode(HouseholdIndex.self, from: legacyPayload)

        XCTAssertTrue(decoded.orphanedPersonalTaskIDs.isEmpty)
    }
}
