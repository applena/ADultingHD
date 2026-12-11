import XCTest

@MainActor
final class ScheduleEditorUITests: XCTestCase {
    func testNewTwiceWeeklyTaskCannotSaveWithOneDay() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let addTask = app.buttons["dashboard-add-task"]
        XCTAssertTrue(addTask.waitForExistence(timeout: 10), "Home should show Add task")
        XCTAssertTrue(app.reveal(addTask), "The Home Add task button should be tappable")
        addTask.tap()

        let schedule = app.element("task-form-schedule")
        XCTAssertTrue(schedule.waitForExistence(timeout: 5), "The New Task form should show the schedule picker")
        schedule.tap()
        let frequencyList = app.navigationBars["Schedule"]
        XCTAssertTrue(frequencyList.waitForExistence(timeout: 5), "The picker should open the Schedule choices")
        let twiceWeekly = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Twice Weekly")).firstMatch
        XCTAssertTrue(twiceWeekly.waitForExistence(timeout: 5), "The Schedule choices should include Twice Weekly")
        twiceWeekly.tap()

        let weekdays = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "schedule-weekday-"))
        XCTAssertTrue(weekdays.firstMatch.waitForExistence(timeout: 5), "Choosing Twice Weekly should show the weekday buttons")
        let selectedDays = weekdays.allElementsBoundByIndex.filter(\.isSelected)
        XCTAssertEqual(selectedDays.count, 2, "Both default days should be selected")

        let name = app.textFields["task-form-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The New Task form should show the name field")
        name.tap()
        name.typeText("Schedule validation\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "Return should dismiss the keyboard before tapping a weekday")
        let save = app.buttons["task-form-save"]
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), "Both default days should form a valid schedule")

        let day = try XCTUnwrap(selectedDays.first)
        XCTAssertTrue(day.wait(for: \.isHittable, toEqual: true, timeout: 5), "A selected weekday should be tappable")
        day.tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 5), "A Twice Weekly task must not save with only one day selected")
        day.tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), "Restoring the second day should enable saving again")
        app.buttons["Cancel"].tap()
    }
}
