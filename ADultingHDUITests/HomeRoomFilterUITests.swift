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

        let complete = app.buttons["Mark complete"].firstMatch
        XCTAssertTrue(complete.waitForExistence(timeout: 5), "Living Room should list its due chore")
        complete.tap()

        // Celebrations dismiss themselves; the list below is what matters.
        XCTAssertFalse(app.staticTexts["Nothing due right now"].waitForExistence(timeout: 3),
                       "Home should not report caught up while other rooms have chores due")
        XCTAssertTrue(app.buttons["Mark complete"].firstMatch.waitForExistence(timeout: 5),
                      "The remaining chores should be listed after the room is finished")
    }

    func testSelectedRoomStaysWhileItHasListedChores() throws {
        let kitchen = app.buttons["Kitchen"].firstMatch
        XCTAssertTrue(app.reveal(kitchen), "The Kitchen chip should be on Home")
        kitchen.tap()

        let completeButtons = app.buttons.matching(NSPredicate(format: "label == %@", "Mark complete"))
        XCTAssertTrue(completeButtons.firstMatch.waitForExistence(timeout: 5), "Kitchen should list its due chores")
        let before = completeButtons.count
        XCTAssertGreaterThanOrEqual(before, 2, "Kitchen has two chores due in the demo household")

        completeButtons.firstMatch.tap()
        XCTAssertTrue(app.buttons["Kitchen"].firstMatch.waitForExistence(timeout: 5),
                      "The Kitchen chip should stay while Kitchen still has a chore")
        XCTAssertTrue(app.waitForCount(of: completeButtons, equalTo: before - 1, timeout: 5),
                      "Home should keep filtering to Kitchen after one chore is finished")
    }
}

private extension XCUIApplication {
    /// Polls until `query` matches `count` elements, since rows disappear asynchronously.
    func waitForCount(of query: XCUIElementQuery, equalTo count: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if query.count == count { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return query.count == count
    }
}
