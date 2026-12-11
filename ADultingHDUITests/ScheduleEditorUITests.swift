import XCTest

@MainActor
final class ScheduleEditorUITests: XCTestCase {
    func testNewTwiceWeeklyTaskCannotSaveWithOneDay() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let addTask = app.buttons["dashboard-add-task"]
        XCTAssertTrue(addTask.waitForExistence(timeout: 10))
        XCTAssertTrue(app.reveal(addTask))
        addTask.tap()

        let name = app.textFields["task-form-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        name.tap()
        // Close the keyboard before opening the picker so the menu stays in place during the tap.
        name.typeText("Schedule validation\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let save = app.buttons["task-form-save"]
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), "The task name should enable Add")

        let schedule = app.element("task-form-schedule")
        XCTAssertTrue(schedule.wait(for: \.isHittable, toEqual: true, timeout: 5))
        schedule.tap()
        let twiceWeekly = app.buttons["Twice Weekly"]
        XCTAssertTrue(twiceWeekly.wait(for: \.isHittable, toEqual: true, timeout: 5))
        twiceWeekly.tap()

        let weekdays = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "schedule-weekday-"))
        XCTAssertTrue(weekdays.firstMatch.waitForExistence(timeout: 5), "Choosing Twice Weekly should show the weekday buttons")
        let selectedDays = weekdays.allElementsBoundByIndex.filter(\.isSelected)
        XCTAssertEqual(selectedDays.count, 2, "Both default days should be selected")
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), "Both default days should form a valid schedule")

        let day = try XCTUnwrap(selectedDays.first)
        XCTAssertTrue(day.wait(for: \.isHittable, toEqual: true, timeout: 5))
        day.tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 5), "A Twice Weekly task must not save with only one day selected")
        day.tap()
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5), "Restoring the second day should enable saving again")
        app.buttons["Cancel"].tap()
    }
}
