import XCTest
@testable import ADultingHD

final class WelcomeOnboardingFlowTests: XCTestCase {
    func testCreatingRouteIsNameThenChores() {
        var flow = WelcomeOnboardingFlow()
        flow.start(.creating)

        XCTAssertEqual(flow.current, .playerName)
        XCTAssertEqual(flow.progressSteps, [.playerName, .chores])
        XCTAssertFalse(flow.isLastStep)
        flow.advance()
        XCTAssertEqual(flow.current, .chores)
        XCTAssertTrue(flow.isLastStep)
        XCTAssertEqual(flow.progressPosition, 2)

        flow.advance()
        XCTAssertEqual(flow.current, .chores, "Advancing past the last step does nothing")

        flow.back()
        XCTAssertEqual(flow.current, .playerName)
        XCTAssertFalse(flow.canGoBack)
    }

    func testResumesAtSavedStepWithBackHistory() {
        var flow = WelcomeOnboardingFlow()
        flow.start(.creating, resumingAt: .chores)

        XCTAssertEqual(flow.current, .chores)
        XCTAssertTrue(flow.canGoBack)
        flow.back()
        XCTAssertEqual(flow.current, .playerName)
    }

    func testResumeIgnoresAStepTheRouteDoesNotHave() {
        var flow = WelcomeOnboardingFlow()
        flow.start(.creating, resumingAt: .joinHousehold)

        XCTAssertEqual(flow.current, .playerName)
        XCTAssertFalse(flow.canGoBack)
    }

    func testPendingInviteIsNameThenJoin() {
        var flow = WelcomeOnboardingFlow()
        flow.start(.pendingInvite(id: "invite-1", householdName: "Maple House", inviterName: "Alex"))

        XCTAssertEqual(flow.current, .playerName)
        XCTAssertEqual(flow.progressSteps, [.playerName, .joinHousehold])
        XCTAssertEqual(flow.route.householdName, "Maple House")
        XCTAssertEqual(flow.route.inviterName, "Alex")
        XCTAssertEqual(flow.route.pendingInviteID, "invite-1")

        flow.advance()
        XCTAssertEqual(flow.current, .joinHousehold)
        XCTAssertTrue(flow.isLastStep)
    }

    func testAcceptingInviteKeepsJoinSteps() {
        var flow = WelcomeOnboardingFlow()
        flow.start(.pendingInvite(id: "invite-1", householdName: "Maple House", inviterName: "Alex"))
        flow.advance()

        flow.markInviteAccepted(Household.newLocal(name: "Maple House", members: []))

        XCTAssertNil(flow.route.pendingInviteID)
        XCTAssertEqual(flow.route.householdName, "Maple House")
        XCTAssertEqual(flow.progressSteps, [.playerName, .joinHousehold])
        XCTAssertEqual(flow.current, .joinHousehold)
    }
}
