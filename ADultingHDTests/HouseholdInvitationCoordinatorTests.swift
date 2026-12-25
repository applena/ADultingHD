import XCTest
@testable import ADultingHD

/// The invitation state machine on its own, without a `DataStore`.
@MainActor
final class HouseholdInvitationCoordinatorTests: XCTestCase {
    private struct Invite: Identifiable, Equatable { let id: String }

    private var coordinator: HouseholdInvitationCoordinator<Invite, Invite>!

    override func setUp() async throws {
        try await super.setUp()
        coordinator = HouseholdInvitationCoordinator()
    }

    private func info(_ zone: String) -> HouseholdShareInfo {
        HouseholdShareInfo(shareRecordName: "share", zoneName: zone, ownerUserRecordName: "_owner", title: "Home", inviterName: nil)
    }

    func testInvitationsShowOneAtATimeInArrivalOrderWithoutDuplicates() {
        coordinator.stage(Invite(id: "a"))
        coordinator.stage(Invite(id: "b"))
        coordinator.stage(Invite(id: "a"))
        coordinator.stage(Invite(id: "b"))

        XCTAssertEqual(coordinator.pending, Invite(id: "a"))
        coordinator.decline()
        XCTAssertEqual(coordinator.pending, Invite(id: "b"))
        coordinator.finish("a")
        XCTAssertEqual(coordinator.pending, Invite(id: "b"), "Finishing an invitation that isn't showing changes nothing")
        coordinator.finish("b")
        XCTAssertNil(coordinator.pending, "Each invitation showed once")
    }

    func testOnlyOneJoinRunsAndDeclineWaitsForIt() async throws {
        coordinator.stage(Invite(id: "a"))
        try await coordinator.join {
            XCTAssertTrue(coordinator.isJoining)
            coordinator.decline()
            XCTAssertEqual(coordinator.pending, Invite(id: "a"), "Declining during a join does nothing")
            do {
                try await coordinator.join {}
                XCTFail("A second join must not start")
            } catch IncomingHouseholdShareError.invitationBusy {}
        }
        XCTAssertFalse(coordinator.isJoining)
    }

    func testAShareIsAcceptedOnceUntilItsJoinCommits() async throws {
        let share = info("zone")
        var accepts = 0
        let accept: @MainActor () async throws -> HouseholdShareInfo = { accepts += 1; return share }

        _ = try await coordinator.accepted(share.invitationID, accept: accept)
        _ = try await coordinator.accepted(share.invitationID, accept: accept)
        XCTAssertEqual(accepts, 1, "A retried join reuses the acceptance")

        coordinator.committed(share.invitationID)
        _ = try await coordinator.accepted(share.invitationID, accept: accept)
        XCTAssertEqual(accepts, 2)
    }

    func testOnboardingShareClearsOnlyForItsOwnID() {
        coordinator.stageOnboarding(Invite(id: "a"))
        coordinator.clearOnboarding("b")
        XCTAssertEqual(coordinator.onboardingShare, Invite(id: "a"))
        coordinator.clearOnboarding("a")
        XCTAssertNil(coordinator.onboardingShare)

        coordinator.stageOnboarding(Invite(id: "c"))
        coordinator.clearOnboarding()
        XCTAssertNil(coordinator.onboardingShare)
    }

    func testInvitationIDsAreStablePerShare() {
        XCTAssertEqual(info("one").invitationID, info("one").invitationID)
        XCTAssertNotEqual(info("one").invitationID, info("two").invitationID)
    }

    func testResetAllClearsPendingQueuedOnboardingAcceptedAndLinkError() async throws {
        let share = info("zone")
        var accepts = 0
        let accept: @MainActor () async throws -> HouseholdShareInfo = { accepts += 1; return share }

        coordinator.stage(Invite(id: "a"))
        coordinator.stage(Invite(id: "b"))
        coordinator.stageOnboarding(Invite(id: "onboard"))
        coordinator.linkError = HouseholdShareDiagnostic(message: "Err", code: "E1", technicalDetails: "detail")
        _ = try await coordinator.accepted(share.invitationID, accept: accept)
        XCTAssertEqual(accepts, 1)

        coordinator.resetAll()

        XCTAssertNil(coordinator.pending)
        XCTAssertNil(coordinator.onboardingShare)
        XCTAssertNil(coordinator.linkError)
        coordinator.decline()
        XCTAssertNil(coordinator.pending, "Queued invitations must also be cleared")

        _ = try await coordinator.accepted(share.invitationID, accept: accept)
        XCTAssertEqual(accepts, 2, "Accepted share cache must be cleared on resetAll")
    }
}
