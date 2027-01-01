import XCTest

@MainActor
final class DuplicateReviewUITests: XCTestCase {
    func testRemovingOneOfTwoDuplicatesFromReviewScreen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()

        // The demo home already has "Take out trash"; add a second one to make a duplicate.
        let addTask = app.homeAddTaskButton
        XCTAssertTrue(addTask.waitForExistence(timeout: 10), "Home should show Add task")
        XCTAssertTrue(app.reveal(addTask), "The Home Add task button should be tappable")
        addTask.tap()
        let name = app.textFields["task-form-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The New Task form should show the name field")
        name.tap()
        name.typeText("Take out trash\n")
        let save = app.buttons["task-form-save"]
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), "A name alone should be enough to save")
        save.tap()

        XCTAssertTrue(app.open(tab: "Tasks", header: "tasks-root-header"))
        let search = app.element("tasks-search-field")
        XCTAssertTrue(search.waitForExistence(timeout: 5), "Tasks should show the search field")
        search.tap()
        search.typeText("Take out trash\n")
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Take out trash"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5), "Both chores should be listed before the review")
        let rowsBeforeRemoval = rows.count
        let review = app.buttons["Review possible duplicate chores"]
        XCTAssertTrue(review.waitForExistence(timeout: 5), "Two chores with one name should offer the duplicate review")
        review.tap()

        let navBar = app.navigationBars["Possible duplicates"]
        XCTAssertTrue(navBar.waitForExistence(timeout: 5), "The review screen should open")
        let removeLabels = app.buttons.matching(NSPredicate(format: "label == %@", "Remove"))
        XCTAssertEqual(removeLabels.count, 2, "Both duplicates should have a Remove button")

        // Cancelling the confirmation keeps both chores and the review screen.
        removeLabels.element(boundBy: 0).tap()
        let confirm = app.buttons["Delete Take out trash"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Remove should ask for confirmation over the review screen")
        // The confirmation has no Cancel button; tapping above it dismisses it.
        let window = app.windows.firstMatch
        let outside = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        XCTAssertLessThan(outside.screenPoint.y, confirm.frame.minY, "The dismissal tap should land above the confirmation")
        outside.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5), "Tapping outside should dismiss the confirmation")
        XCTAssertTrue(navBar.waitForExistence(timeout: 2), "Cancelling should keep the review screen open")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Remove")).count, 2, "Cancelling should keep both chores")

        // Confirming deletes only the chore that was removed.
        removeLabels.element(boundBy: 0).tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "Remove should ask for confirmation again")
        confirm.tap()
        XCTAssertTrue(app.staticTexts["No Duplicates Left"].waitForExistence(timeout: 5), "With no duplicates left, the review screen should say so")
        XCTAssertTrue(navBar.exists, "The review screen should stay open after a removal")
        XCTAssertEqual(removeLabels.count, 0, "No Remove buttons should remain once one duplicate is gone")

        app.buttons["Done"].tap()
        XCTAssertTrue(app.element("tasks-root-header").waitForExistence(timeout: 5))
        // The list is lazy, so the search narrows it to the chores. Each row nests several
        // matching elements, so compare element counts before and after the removal.
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5), "The remaining chore should stay in the list")
        XCTAssertLessThan(rows.count, rowsBeforeRemoval, "Confirming should remove one of the two chores from the list")
    }
}
