import XCTest

extension XCUIApplication {
    var homeAddTaskButton: XCUIElement {
        buttons["dashboard-add-task"]
    }

    /// The first element of any type with accessibility identifier `id`.
    func element(_ id: String) -> XCUIElement {
        descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Opens `tab` and waits for its root header, so the screen has rendered.
    /// Handles the iPhone tab bar and the iPad sidebar `TabView` becomes.
    @discardableResult
    func open(tab: String, header: String, timeout: TimeInterval = 5) -> Bool {
        let candidates = [tabBars.buttons[tab], cells[tab].firstMatch, buttons[tab].firstMatch]
        candidates.first(where: \.exists)?.tap()
        return element(header).waitForExistence(timeout: timeout)
    }

    /// Scrolls the first scroll view, in whichever direction `element` lies,
    /// until it can be tapped. Returns whether it can.
    @discardableResult
    func reveal(_ element: XCUIElement, maxSwipes: Int = 12) -> Bool {
        guard element.waitForExistence(timeout: 3) else { return false }
        let scroll = scrollViews.firstMatch
        for _ in 0..<maxSwipes where !element.isHittable {
            if element.frame.minY < windows.firstMatch.frame.minY + 80 {
                scroll.swipeDown()
            } else {
                scroll.swipeUp()
            }
        }
        return element.isHittable
    }
}

extension XCTestCase {
    @MainActor
    func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
