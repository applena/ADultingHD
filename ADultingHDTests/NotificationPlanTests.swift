import XCTest
@testable import ADultingHD

final class NotificationPlanTests: XCTestCase {
    private let due = Date(timeIntervalSince1970: 1_700_000_000)

    func testNoTaskAlertWhenPerTaskAlertsAreOff() {
        XCTAssertNil(NotificationManager.taskReminderComponents(dueDate: due, alertsEnabled: false, hour: 9, minute: 0))
    }

    func testNoTaskAlertWithoutDueDate() {
        XCTAssertNil(NotificationManager.taskReminderComponents(dueDate: nil, alertsEnabled: true, hour: 9, minute: 0))
    }

    func testTaskAlertFiresOnDueDayAtReminderTime() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let components = NotificationManager.taskReminderComponents(dueDate: due, alertsEnabled: true, hour: 7, minute: 30, calendar: utc)
        XCTAssertEqual(components?.day, utc.component(.day, from: due))
        XCTAssertEqual(components?.hour, 7)
        XCTAssertEqual(components?.minute, 30)
    }

    @MainActor
    func testTaskAlertsDefaultOffForNewInstallsAndOnForExistingOnes() throws {
        let newSuite = "test-\(UUID().uuidString)"
        let newInstall = try XCTUnwrap(UserDefaults(suiteName: newSuite))
        defer { newInstall.removePersistentDomain(forName: newSuite) }
        XCTAssertFalse(NotificationManager.initialTaskDueAlertsEnabled(defaults: newInstall))

        let oldSuite = "test-\(UUID().uuidString)"
        let existing = try XCTUnwrap(UserDefaults(suiteName: oldSuite))
        defer { existing.removePersistentDomain(forName: oldSuite) }
        existing.set(true, forKey: PrefKey.hasCompletedOnboarding)
        XCTAssertTrue(NotificationManager.initialTaskDueAlertsEnabled(defaults: existing))
        // Decided once: a later onboarding flag change doesn't flip it.
        newInstall.set(true, forKey: PrefKey.hasCompletedOnboarding)
        XCTAssertFalse(NotificationManager.initialTaskDueAlertsEnabled(defaults: newInstall))
    }
}
