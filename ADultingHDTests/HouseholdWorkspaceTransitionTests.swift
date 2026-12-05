import XCTest
@testable import ADultingHD

/// Household delete, leave and rename decisions, without a `DataStore`.
final class HouseholdWorkspaceTransitionTests: XCTestCase {
    private let home = Household.newLocal(name: "Home", members: [])
    private let cabin = Household.newLocal(name: "Cabin", members: [])
    private let joined = Household.newJoined(
        name: "Friends", members: [], zoneName: "zone", ownerUserRecordName: "_owner"
    )
    private let fresh = Household.newLocal(name: "Fresh", members: [])

    private func index(_ households: [Household], active: Household) -> HouseholdIndex {
        HouseholdIndex(households: households, activeHouseholdId: active.id, schemaVersion: HouseholdIndex.currentSchemaVersion)
    }

    func testDeletingAnInactiveHouseholdOnlyRemovesIt() {
        let transition = HouseholdWorkspaceStore.deleting(cabin.id, from: index([home, cabin], active: home), fresh: fresh)
        guard case .removeInactive(let id) = transition else { return XCTFail("\(transition)") }
        XCTAssertEqual(id, cabin.id)
    }

    func testDeletingTheActiveHouseholdSwitchesToAnother() {
        let transition = HouseholdWorkspaceStore.deleting(home.id, from: index([home, cabin], active: home), fresh: fresh)
        guard case .removeAndActivate(let removed, let active) = transition else { return XCTFail("\(transition)") }
        XCTAssertEqual(removed, home.id)
        XCTAssertEqual(active, cabin.id)
    }

    func testDeletingTheLastHouseholdStartsOver() {
        let transition = HouseholdWorkspaceStore.deleting(home.id, from: index([home], active: home), fresh: fresh)
        guard case .replaceAndActivate(let removed, let household) = transition else { return XCTFail("\(transition)") }
        XCTAssertEqual(removed, home.id)
        XCTAssertEqual(household.id, fresh.id)
    }

    func testLeavingPrefersAnOwnedHousehold() {
        let transition = HouseholdWorkspaceStore.leaving(joined.id, from: index([joined, home], active: joined), fresh: fresh)
        guard case .removeAndActivate(let removed, let active) = transition else { return XCTFail("\(transition)") }
        XCTAssertEqual(removed, joined.id)
        XCTAssertEqual(active, home.id)
    }

    func testLeavingWithNothingOwnedStartsOver() {
        let transition = HouseholdWorkspaceStore.leaving(joined.id, from: index([joined], active: joined), fresh: fresh)
        guard case .replaceAndActivate(let removed, let household) = transition else { return XCTFail("\(transition)") }
        XCTAssertEqual(removed, joined.id)
        XCTAssertEqual(household.id, fresh.id)
    }

    func testRenameEndsBootstrapUnlessKept() throws {
        let bootstrap = Household.newLocal(name: "My Home", members: [], isOnboardingBootstrap: true)
        let start = index([bootstrap], active: bootstrap)

        let kept = try XCTUnwrap(HouseholdWorkspaceStore.renaming(bootstrap.id, to: "Den", in: start, keepsBootstrap: true))
        XCTAssertEqual(kept.households.first?.name, "Den")
        XCTAssertEqual(kept.households.first?.isOnboardingBootstrap, true)

        let renamed = try XCTUnwrap(HouseholdWorkspaceStore.renaming(bootstrap.id, to: "Loft", in: kept))
        XCTAssertEqual(renamed.households.first?.name, "Loft")
        XCTAssertEqual(renamed.households.first?.isOnboardingBootstrap, false)

        XCTAssertNil(HouseholdWorkspaceStore.renaming(UUID(), to: "Nowhere", in: renamed))
    }
}
