import XCTest

@MainActor
final class OnboardingUITests: XCTestCase {
    let app = XCUIApplication()

    func testOnboardingFlow() throws {
        continueAfterFailure = false
        app.launchArguments = ["-demo", "-onboarding"]
        app.launch()

        XCTAssertTrue(app.element("onboarding-page-player-name").waitForExistence(timeout: 5), "The player's name should be the first onboarding page")
        let playerName = app.textFields["onboarding-player-name-field"]
        XCTAssertTrue(playerName.waitForExistence(timeout: 3))
        replaceText(in: playerName, with: "Alex")
        capture(app, "Onboarding_01_player_name")
        tapPrimaryAction()

        XCTAssertTrue(app.element("onboarding-page-suggestions").waitForExistence(timeout: 5), "Picking chores should follow the player's name")
        let choreButtons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "onboarding-starter-chore-"))
        XCTAssertEqual(choreButtons.count, 5, "The chore picker should begin with five ideas")
        let kitchen = app.buttons["onboarding-location-kitchen"]
        XCTAssertTrue(kitchen.waitForExistence(timeout: 3), "Space filters should include the kitchen")
        kitchen.tap()
        let showMoreChores = app.buttons["onboarding-show-more-chores"]
        XCTAssertTrue(showMoreChores.waitForExistence(timeout: 3))
        XCTAssertTrue(app.element("onboarding-starter-chore-count").exists)
        scrollClearOfActionBar(showMoreChores)
        showMoreChores.tap()
        XCTAssertGreaterThan(choreButtons.count, 5, "Show more should append another suggestion batch")
        capture(app, "Onboarding_02_pick_chores")
        tapPrimaryAction()

        XCTAssertTrue(
            app.element("first-chore-coach").waitForExistence(timeout: 5) || app.element("first-chore-explainer").exists,
            "Finishing onboarding should coach the first chore on the dashboard"
        )
        capture(app, "Onboarding_03_first_chore_coach")
        XCTAssertTrue(
            app.tabBars.firstMatch.waitForExistence(timeout: 3) || app.element("home-root-header").waitForExistence(timeout: 3),
            "Completing onboarding should reach the iPhone tabs or iPad home layout"
        )
    }

    private func tapPrimaryAction() {
        let primary = app.buttons["onboarding-primary-action"]
        XCTAssertTrue(primary.waitForExistence(timeout: 3))
        if !primary.isHittable, app.keyboards.buttons["Return"].exists {
            app.keyboards.buttons["Return"].tap()
        }
        XCTAssertTrue(primary.isEnabled, "Primary onboarding action should be enabled")
        if primary.isHittable {
            primary.tap()
        } else {
            primary.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    private func replaceText(in field: XCUIElement, with text: String) {
        field.tap()
        let existingCount = (field.value as? String)?.count ?? 0
        if existingCount > 0 {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: existingCount))
        }
        field.typeText(text)
    }

    /// Scrolls until `element` sits fully above the pinned action bar.
    private func scrollClearOfActionBar(_ element: XCUIElement, maxSwipes: Int = 6) {
        let actionBar = app.buttons["onboarding-primary-action"]
        for _ in 0..<maxSwipes {
            guard element.exists, actionBar.exists else { return }
            if element.frame.maxY < actionBar.frame.minY { return }
            app.swipeUp()
        }
    }
}
