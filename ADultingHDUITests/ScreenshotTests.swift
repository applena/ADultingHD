import XCTest

/// App Store screenshot capture only. Not run in CI; the screenshot script
/// runs it on purpose. Functional checks live in `NavigationUITests`.
@MainActor
final class ScreenshotTests: XCTestCase {
    let app = XCUIApplication()

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        app.launchArguments = ["-demo"]
        app.launch()
    }

    func testTakeAppStoreScreenshots() throws {
        XCTAssertTrue(app.homeAddTaskButton.waitForExistence(timeout: 10), "Home should show Add task")
        capture(app, "01_Dashboard")

        let screens = [
            (tab: "Tasks", header: "tasks-root-header", name: "02_Tasks"),
            (tab: "Schedule", header: "schedule-root-header", name: "03_Schedule"),
            (tab: "Leaderboard", header: "leaderboard-root-header", name: "04_Leaderboard"),
            (tab: "Profile", header: "profile-root-header", name: "05_Profile"),
        ]
        for screen in screens {
            XCTAssertTrue(app.open(tab: screen.tab, header: screen.header), "Missing \(screen.tab)")
            capture(app, screen.name)
        }

        let customize = app.element("profile-customize-avatar")
        XCTAssertTrue(customize.waitForExistence(timeout: 3))
        customize.tap()
        XCTAssertTrue(app.navigationBars["Avatar Shop"].waitForExistence(timeout: 5))
        capture(app, "06_AvatarShop")
    }
}
