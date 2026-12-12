import XCTest

@MainActor
final class HouseholdInvitationUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        app.terminate()
        try await super.tearDown()
    }

    func testExistingUserCanChooseAndDeclineInvitation() {
        launch()
        XCTAssertEqual(app.staticTexts["household-invitation-name"].label, "Maple Home")
        XCTAssertTrue(app.staticTexts["household-invitation-inviter"].label.hasPrefix("Alex "))
        let add = app.buttons["household-invitation-add"]
        let merge = app.buttons["household-invitation-merge"]
        XCTAssertEqual(add.value as? String, "Selected")
        capture(app, "Invitation_Light_Overview")
        XCTAssertTrue(app.reveal(merge))
        merge.tap()
        XCTAssertEqual(merge.value as? String, "Selected")
        XCTAssertTrue(app.element("household-invitation-merge-source").exists)
        XCTAssertTrue(app.reveal(add))
        add.tap()
        XCTAssertEqual(add.value as? String, "Selected")
        XCTAssertFalse(app.element("household-invitation-merge-source").exists)
        let decline = app.buttons["household-invitation-decline"]
        XCTAssertTrue(app.reveal(decline))
        decline.tap()
        assertActiveHousehold("Demo House")
        XCTAssertFalse(invitationPage.exists)
    }

    func testAddAndMergeJoinInvitedHouseholdAndKeepOriginal() {
        for mergeChores in [false, true] {
            launch()
            if mergeChores {
                let merge = app.buttons["household-invitation-merge"]
                XCTAssertTrue(app.reveal(merge))
                merge.tap()
                XCTAssertEqual(merge.value as? String, "Selected")
                let source = app.element("household-invitation-merge-source")
                XCTAssertTrue(app.reveal(source))
                capture(app, "Invitation_Light_Merge")
            }
            accept()
            assertActiveHousehold("Maple Home")
            assertOriginalHouseholdRemains()
            app.terminate()
        }
    }

    func testRecipientCanBringChoresAfterJoiningWithoutAnotherInvite() {
        launch()
        accept()
        assertActiveHousehold("Maple Home")
        app.buttons["household-switcher"].tap()
        let bringChores = app.buttons["household-merge-chores"]
        XCTAssertTrue(bringChores.waitForExistence(timeout: 3))
        bringChores.tap()
        let picker = app.element("household-chore-source")
        XCTAssertTrue(picker.waitForExistence(timeout: 3))
        picker.tap()
        app.buttons["Demo House"].tap()
        capture(app, "Household_Merge_After_Joining")
        let merge = app.buttons["household-merge-submit"]
        XCTAssertTrue(merge.isEnabled)
        merge.tap()
        let success = app.element("household-merge-success")
        XCTAssertTrue(success.waitForExistence(timeout: 8))
        capture(app, "Household_Merge_Complete")
        app.buttons["Done"].tap()
        assertActiveHousehold("Maple Home")
        assertOriginalHouseholdRemains()
    }

    func testFailedJoinKeepsInvitationAndCanRetry() {
        launch(extraArguments: ["-household-invitation-fail-once"])
        accept()
        let error = app.element("household-invitation-error")
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertTrue(invitationPage.exists)
        XCTAssertTrue(app.staticTexts["household-invitation-name"].exists)
        XCTAssertTrue(app.reveal(error))
        capture(app, "Invitation_Retry")
        let retry = app.buttons["household-invitation-accept"]
        XCTAssertTrue(app.reveal(retry))
        XCTAssertEqual(retry.label, "Try again")
        retry.tap()
        assertActiveHousehold("Maple Home")
    }

    func testDarkAccessibilityMergeRemainsReachableAndJoins() {
        launch(extraArguments: ["-household-invitation-dark", "-household-invitation-accessibility"])
        capture(app, "Invitation_Dark_Accessibility_Overview")

        let merge = app.buttons["household-invitation-merge"]
        XCTAssertTrue(app.reveal(merge))
        merge.tap()
        XCTAssertEqual(merge.value as? String, "Selected")
        let source = app.element("household-invitation-merge-source")
        XCTAssertTrue(app.reveal(source))
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThanOrEqual(source.frame.minX, window.minX)
        XCTAssertLessThanOrEqual(source.frame.maxX, window.maxX)

        let join = app.buttons["household-invitation-accept"]
        XCTAssertTrue(app.reveal(join))
        XCTAssertTrue(join.isEnabled)
        XCTAssertEqual(join.label, "Join and merge chores")
        XCTAssertGreaterThanOrEqual(join.frame.minX, window.minX)
        XCTAssertLessThanOrEqual(join.frame.maxX, window.maxX)
        capture(app, "Invitation_Dark_Accessibility_Merge")
        join.tap()
        assertActiveHousehold("Maple Home")
    }

    private var invitationPage: XCUIElement {
        app.element("household-invitation-page")
    }

    private func launch(extraArguments: [String] = []) {
        app.launchArguments = ["-demo", "-household-invitation-preview"] + extraArguments
        app.launch()
        XCTAssertTrue(invitationPage.waitForExistence(timeout: 10), "An existing user must see the incoming invitation before their home")
    }

    private func accept() {
        let button = app.buttons["household-invitation-accept"]
        XCTAssertTrue(app.reveal(button))
        XCTAssertTrue(button.isEnabled)
        button.tap()
    }

    private func assertActiveHousehold(_ name: String) {
        let activeHousehold = NSPredicate(
            format: "identifier == %@ AND value == %@", "household-switcher", name
        )
        let switcher = app.buttons.matching(activeHousehold).firstMatch
        XCTAssertTrue(
            switcher.waitForExistence(timeout: 8),
            "Home should show \(name) as the active household"
        )
    }

    private func assertOriginalHouseholdRemains() {
        app.buttons["household-switcher"].tap()
        XCTAssertTrue(app.buttons["Demo House"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Maple Home"].exists)
    }
}
