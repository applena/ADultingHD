import XCTest

/// Functional checks on the demo household: navigation chrome, task
/// details, supplies, and stats. Runs nightly in CI (`ui-tests`).
@MainActor
final class NavigationUITests: XCTestCase {
    let app = XCUIApplication()

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        app.launchArguments = ["-demo"]
        app.launch()
        XCTAssertTrue(app.homeAddTaskButton.waitForExistence(timeout: 10), "Home should show Add task")
    }

    func testRootTabsUseCompactNavigationChrome() throws {
        let tabs = [
            (name: "Home", header: "home-root-header"),
            (name: "Tasks", header: "tasks-root-header"),
            (name: "Schedule", header: "schedule-root-header"),
            (name: "Leaderboard", header: "leaderboard-root-header"),
            (name: "Profile", header: "profile-root-header"),
        ]
        let window = app.windows.firstMatch

        for tab in tabs {
            XCTAssertTrue(app.open(tab: tab.name, header: tab.header, timeout: 3), "Missing \(tab.name) landing header")
            XCTAssertLessThan(
                app.element(tab.header).frame.minY,
                window.frame.height * 0.22,
                "\(tab.name) reserves an oversized empty navigation region"
            )
            let tabButton = app.tabBars.buttons[tab.name]
            if tabButton.exists {
                XCTAssertTrue(tabButton.isHittable, "\(tab.name) tab should remain tappable")
            }
        }

        let profileScroll = app.scrollViews.firstMatch
        let finalProfileRow = app.element("profile-final-room-row")
        let tabBar = app.tabBars.firstMatch
        for _ in 0..<12 {
            let isClear = finalProfileRow.isHittable
                && (!tabBar.exists || finalProfileRow.frame.maxY < tabBar.frame.minY)
            if isClear { break }
            profileScroll.swipeUp()
        }
        XCTAssertTrue(finalProfileRow.isHittable, "The final Profile row should scroll above the tab bar")
        if tabBar.exists {
            XCTAssertLessThan(
                finalProfileRow.frame.maxY,
                tabBar.frame.minY,
                "The floating tab bar should not cover the final Profile row"
            )
        }
    }

    func testDemoLeaderboardRanksEveryMember() throws {
        XCTAssertTrue(app.open(tab: "Leaderboard", header: "leaderboard-root-header"))
        XCTAssertFalse(app.element("leaderboard-empty").exists, "Demo completions should be attributed to household members")
    }

    func testTaskScopeCanBeChangedFromTaskDetails() throws {
        XCTAssertTrue(app.open(tab: "Tasks", header: "tasks-root-header"))
        let search = app.element("tasks-search-field")
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Do dishes")
        let task = app.staticTexts["Do dishes"].firstMatch
        XCTAssertTrue(task.waitForExistence(timeout: 5))
        task.tap()

        let scope = app.buttons["task-scope-menu"]
        XCTAssertTrue(app.reveal(scope))
        scope.tap()
        app.buttons["Personal"].firstMatch.tap()
        XCTAssertTrue(app.element("task-personal-note").waitForExistence(timeout: 5))

        scope.tap()
        app.buttons["Household"].firstMatch.tap()
        XCTAssertTrue(app.element("task-assignees").waitForExistence(timeout: 5))
    }

    // TestFlight build 84 crashed (UICollectionView invalid item count) when
    // a task row was swipe-deleted from the unfiltered Tasks list.
    func testSwipeDeletingAnActiveTaskKeepsTheAppRunning() throws {
        let row = taskRow("Do dishes")
        row.swipeLeft()
        tapButton("Delete")
        confirmDeleteKeepsAppRunning("Do dishes")
    }

    func testSwipeDeletingAPausedTaskKeepsTheAppRunning() throws {
        let row = pausedTaskRow("Do dishes")
        row.swipeLeft()
        tapButton("Delete")
        confirmDeleteKeepsAppRunning("Do dishes")
    }

    func testFullSwipeDeletingAPausedTaskKeepsTheAppRunning() throws {
        let row = pausedTaskRow("Do dishes")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: -0.3, dy: 0.5)))
        confirmDeleteKeepsAppRunning("Do dishes")
    }

    func testSuppliesNavigationAndShoppingList() throws {
        XCTAssertTrue(app.open(tab: "Tasks", header: "tasks-root-header"))
        let suppliesLink = app.buttons["tasks-supplies-link"]
        XCTAssertTrue(suppliesLink.waitForExistence(timeout: 5))
        suppliesLink.tap()
        XCTAssertTrue(app.element("supplies-root-header").waitForExistence(timeout: 5), "Supplies should be reachable from iOS navigation")

        let shoppingListButton = app.buttons["supplies-shopping-list-button"]
        XCTAssertTrue(shoppingListButton.waitForExistence(timeout: 3), "Shopping list should expose low and out-of-stock supplies")
        shoppingListButton.tap()
        XCTAssertTrue(app.navigationBars["Shopping List"].waitForExistence(timeout: 3), "Shopping list should open from Supplies")
        // Demo data: Toilet cleaner is out of stock.
        XCTAssertTrue(app.staticTexts["Toilet cleaner"].exists, "Out-of-stock demo supplies should appear in the shopping list")
    }

    func testDetailedStatsRemainReachableFromProfile() throws {
        XCTAssertTrue(app.open(tab: "Profile", header: "profile-root-header"))
        let statsLink = app.element("profile-detailed-stats-link")
        XCTAssertTrue(app.reveal(statsLink), "Detailed Stats should remain reachable from Profile")
        statsLink.tap()
        XCTAssertTrue(app.element("stats-root-header").waitForExistence(timeout: 3), "Profile should navigate to Detailed Stats")
    }

    private func taskRow(_ name: String) -> XCUIElement {
        XCTAssertTrue(app.open(tab: "Tasks", header: "tasks-root-header"))
        let row = app.cells.containing(.staticText, identifier: name).firstMatch
        // The List is lazy, so a row below the fold doesn't exist until scrolled
        // to. `reveal` can't do that: it waits for the element first.
        let list = app.collectionViews.firstMatch
        for _ in 0..<12 where !row.isHittable {
            list.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(row.isHittable, "Missing \(name) row")
        return row
    }

    private func pausedTaskRow(_ name: String) -> XCUIElement {
        let row = taskRow(name)
        row.swipeLeft()
        tapButton("Pause")
        return row
    }

    private func tapButton(_ label: String) {
        let button = app.buttons[label].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), "Missing \(label) button")
        button.tap()
    }

    private func confirmDeleteKeepsAppRunning(_ name: String) {
        tapButton("Delete \(name)")
        XCTAssertTrue(app.staticTexts[name].firstMatch.waitForNonExistence(timeout: 5))
        // The crash came from the List's batch update after the delete animation.
        sleep(1)
        XCTAssertEqual(app.state, .runningForeground, "Deleting \(name) should not crash the app")
    }
}
