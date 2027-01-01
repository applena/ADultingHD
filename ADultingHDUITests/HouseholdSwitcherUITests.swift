import XCTest

/// Creating a household from the Home header menu and from the Household
/// screen. Demo launches are Pro, so these cover the Add Household sheet;
/// the Pro screen for free users needs a non-demo launch (no StoreKit stub).
@MainActor
final class HouseholdSwitcherUITests: XCTestCase {
    let app = XCUIApplication()

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.homeAddTaskButton.waitForExistence(timeout: 10), "Home should show Add task")
    }

    func testHeaderMenuOpensAddHouseholdSheet() {
        let switcher = app.buttons["household-switcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 5))
        switcher.tap()

        let create = app.buttons["New Household…"]
        XCTAssertTrue(create.waitForExistence(timeout: 3), "Menu should list New Household…")
        create.tap()

        XCTAssertTrue(
            app.navigationBars["Add Household"].waitForExistence(timeout: 5),
            "Tapping New Household… should present the Add Household sheet"
        )
    }

    func testHouseholdScreenCreateButtonOpensAddHouseholdSheet() {
        app.buttons["household-switcher"].tap()
        let manage = app.buttons["household-manage"]
        XCTAssertTrue(manage.waitForExistence(timeout: 3))
        manage.tap()

        let create = app.buttons["Create New Household"]
        XCTAssertTrue(app.reveal(create), "Household screen should offer Create New Household")
        create.tap()

        XCTAssertTrue(
            app.navigationBars["Add Household"].waitForExistence(timeout: 5),
            "Create New Household should present the Add Household sheet"
        )
    }
}
