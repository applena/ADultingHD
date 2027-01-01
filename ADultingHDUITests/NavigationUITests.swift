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

    // A chore opened from Home's "Explore more quests" must push its detail,
    // not rebuild the Add Task catalog over the list.
    func testChoreOpenedFromHomeExploreQuestsShowsItsDetails() throws {
        completeDueChores()
        let explore = app.buttons["Explore more quests"].firstMatch
        XCTAssertTrue(app.reveal(explore), "Home should offer Explore more quests once nothing is due")
        explore.tap()

        let tasksSegment = app.segmentedControls.buttons["Tasks"]
        XCTAssertTrue(tasksSegment.waitForExistence(timeout: 5), "The task list should open from Home")
        tasksSegment.tap()

        let chore = app.staticTexts["Clean microwave"].firstMatch
        XCTAssertTrue(app.reveal(chore, inLazy: app.collectionViews.firstMatch), "Missing Clean microwave row")
        chore.tap()
        XCTAssertTrue(app.navigationBars["Clean microwave"].waitForExistence(timeout: 5), "Tapping a chore should open its details")

        goBack()
        XCTAssertTrue(app.segmentedControls.buttons["Tasks"].waitForExistence(timeout: 5), "Back should return to the task list")
        XCTAssertTrue(app.segmentedControls.buttons["Tasks"].isSelected, "The Tasks segment should stay selected after Back")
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
        openSupplies()
        openShoppingList()
        // Demo data: Toilet cleaner is out of stock.
        XCTAssertTrue(app.staticTexts["Toilet cleaner"].exists, "Out-of-stock demo supplies should appear in the shopping list")
    }

    func testSupplyStockStaysInSyncBetweenTaskDetailsAndSupplies() throws {
        // Demo data: Do dishes uses Dish soap, which is in stock.
        let supply = "Dish soap"

        openTaskDetails("Do dishes")
        setStock(of: supply, from: "In Stock", to: "Low")
        goBack()
        openSupplies()
        assertStock(of: supply, is: "Low")
        assertShoppingListContainsOnce(supply)
        goBack()

        openTaskDetails("Do dishes")
        setStock(of: supply, from: "Low", to: "Out")
        goBack()
        openSupplies()
        assertStock(of: supply, is: "Out")
        assertShoppingListContainsOnce(supply)

        // Restock from Supplies: the shopping list and task details follow.
        setStock(of: supply, from: "Out", to: "In Stock")
        openShoppingList()
        XCTAssertFalse(app.staticTexts[supply].exists, "Restocked supplies should leave the shopping list")
        goBack()
        goBack()
        openTaskDetails("Do dishes")
        assertStock(of: supply, is: "In Stock")
    }

    func testDetailedStatsRemainReachableFromProfile() throws {
        XCTAssertTrue(app.open(tab: "Profile", header: "profile-root-header"))
        let statsLink = app.element("profile-detailed-stats-link")
        XCTAssertTrue(app.reveal(statsLink), "Detailed Stats should remain reachable from Profile")
        statsLink.tap()
        XCTAssertTrue(app.element("stats-root-header").waitForExistence(timeout: 3), "Profile should navigate to Detailed Stats")
    }

    private func openTaskDetails(_ name: String) {
        taskRow(name).staticTexts[name].firstMatch.tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 5), "Missing \(name) details")
    }

    /// Completes every chore Home lists as due, so it shows the caught-up state.
    private func completeDueChores() {
        let completeButtons = app.buttons.matching(NSPredicate(format: "label == %@", "Mark complete"))
        for _ in 0..<20 {
            let complete = completeButtons.firstMatch
            guard complete.waitForExistence(timeout: 2) else { return }
            let remaining = completeButtons.count
            XCTAssertTrue(app.reveal(complete), "Due chore should be completable from Home")
            complete.tap()
            let fewer = NSPredicate(format: "count < %d", remaining)
            wait(for: [expectation(for: fewer, evaluatedWith: completeButtons)], timeout: 5)
        }
        XCTAssertFalse(completeButtons.firstMatch.waitForExistence(timeout: 2), "Home still lists due chores after completing 20")
    }

    private func openSupplies() {
        let link = app.buttons["tasks-supplies-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(app.element("supplies-root-header").waitForExistence(timeout: 5), "Supplies should be reachable from iOS navigation")
    }

    private func openShoppingList() {
        let button = app.buttons["supplies-shopping-list-button"]
        // It sits at the top, so it may not exist while the List is scrolled down.
        for _ in 0..<6 where !button.isHittable {
            app.collectionViews.firstMatch.swipeDown()
        }
        XCTAssertTrue(button.isHittable, "Shopping list should expose low and out-of-stock supplies")
        button.tap()
        XCTAssertTrue(app.navigationBars["Shopping List"].waitForExistence(timeout: 5), "Shopping list should open from Supplies")
    }

    private func assertShoppingListContainsOnce(_ supply: String) {
        openShoppingList()
        XCTAssertEqual(app.staticTexts.matching(identifier: supply).count, 1, "\(supply) should be listed once")
        goBack()
    }

    private func goBack() {
        app.navigationBars.buttons.firstMatch.tap()
    }

    private func stockMenu(_ supply: String) -> XCUIElement {
        // A Supplies row merges its children, menu identifier included, so the
        // label tells the menu from the row.
        let menu = app.buttons.matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "supply-stock-\(supply)", "\(supply) stock")
        ).firstMatch
        // Supplies is a lazy List; task details is a plain scroll view.
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(app.reveal(menu, inLazy: list.exists ? list : nil), "Missing \(supply) stock menu")
        return menu
    }

    private func assertStock(of supply: String, is value: String) {
        let menu = stockMenu(supply)
        if menu.value as? String == value { return }
        let matches = expectation(for: NSPredicate(format: "value == %@", value), evaluatedWith: menu)
        wait(for: [matches], timeout: 5)
    }

    private func setStock(of supply: String, from oldValue: String, to newValue: String) {
        assertStock(of: supply, is: oldValue)
        stockMenu(supply).tap()
        tapButton(newValue)
        assertStock(of: supply, is: newValue)
    }

    private func taskRow(_ name: String) -> XCUIElement {
        XCTAssertTrue(app.open(tab: "Tasks", header: "tasks-root-header"))
        let row = app.cells.containing(.staticText, identifier: name).firstMatch
        XCTAssertTrue(app.reveal(row, inLazy: app.collectionViews.firstMatch), "Missing \(name) row")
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
