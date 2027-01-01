import XCTest

/// Home's room chips: finishing the last listed chore in the selected room
/// returns Home to All instead of reporting "Nothing due right now".
@MainActor
final class HomeRoomFilterUITests: XCTestCase {
    let app = XCUIApplication()

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.homeAddTaskButton.waitForExistence(timeout: 10), "Home should show Add task")
    }

    func testFinishingLastChoreInSelectedRoomShowsRemainingChores() throws {
        let livingRoom = app.buttons["Living Room"].firstMatch
        XCTAssertTrue(app.reveal(livingRoom), "The Living Room chip should be on Home")
        livingRoom.tap()

        let completeButtons = app.buttons.matching(NSPredicate(format: "label == %@", "Mark complete"))
        XCTAssertTrue(app.waitForCount(of: completeButtons, equalTo: 1, timeout: 5),
                      "Selecting Living Room should filter Home to its one due chore")
        completeButtons.firstMatch.tap()

        // The room has no listed chore left, so its chip goes and the filter clears.
        XCTAssertTrue(app.buttons["Living Room"].firstMatch.waitForNonExistence(timeout: 5),
                      "The Living Room chip should disappear once its chore is finished")
        XCTAssertFalse(app.staticTexts["Nothing due right now"].exists,
                       "Home should not report caught up while other rooms have chores due")
        XCTAssertTrue(completeButtons.firstMatch.waitForExistence(timeout: 5),
                      "The remaining chores from other rooms should be listed")
    }

    func testSelectedRoomStaysWhileItHasListedChores() throws {
        let kitchen = app.buttons["Kitchen"].firstMatch
        XCTAssertTrue(app.reveal(kitchen), "The Kitchen chip should be on Home")
        kitchen.tap()

        let completeButtons = app.buttons.matching(NSPredicate(format: "label == %@", "Mark complete"))
        XCTAssertTrue(app.waitForCount(of: completeButtons, equalTo: 2, timeout: 5),
                      "Selecting Kitchen should filter Home to its two due chores")

        completeButtons.firstMatch.tap()
        XCTAssertTrue(app.waitForCount(of: completeButtons, equalTo: 1, timeout: 5),
                      "Home should keep filtering to Kitchen after one chore is finished")
        XCTAssertTrue(app.buttons["Kitchen"].firstMatch.exists,
                      "The Kitchen chip should stay while Kitchen still has a chore")
    }
}

private extension XCUIApplication {
    /// Polls until `query` matches `count` elements, since rows change asynchronously.
    func waitForCount(of query: XCUIElementQuery, equalTo count: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if query.count == count { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return query.count == count
    }
}
