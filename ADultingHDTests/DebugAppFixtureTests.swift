#if DEBUG
import XCTest
@testable import ADultingHD

@MainActor
final class DebugAppFixtureTests: XCTestCase {
    func testLaunchFlagCombinations() {
        for demo in [false, true] {
            for onboarding in [false, true] {
                for invitation in [false, true] {
                    var arguments = ["-household-invitation-fail-once", "-household-invitation-dark"]
                    if demo { arguments.append("-demo") }
                    if onboarding { arguments.append("-onboarding") }
                    if invitation { arguments.append("-household-invitation-preview") }
                    let fixture = DebugAppFixture(arguments: arguments)
                    XCTAssertEqual(fixture.isEnabled, demo || onboarding || invitation, "\(arguments)")
                    XCTAssertEqual(fixture.startsOnboarding, onboarding, "\(arguments)")
                    XCTAssertEqual(fixture.previewsInvitation, invitation, "\(arguments)")
                    XCTAssertEqual(fixture.failsFirstInvitationFetch, invitation, "\(arguments)")
                }
            }
        }
    }

    func testFixtureEditsStayInTemporaryWorkspaceAndKeepCloudKitOffline() async throws {
        let directory = try temporaryDirectory()
        let fixture = DebugAppFixture(arguments: ["-demo"])
        let dataStore = fixture.makeDataStore(directory: directory)
        defer { dataStore.defaults.removeObject(forKey: PrefKey.hasCompletedOnboarding) }
        XCTAssertFalse(dataStore.defaults === UserDefaults.standard)
        XCTAssertTrue(dataStore.defaults.bool(forKey: PrefKey.hasCompletedOnboarding))

        await dataStore.load()
        let householdID = dataStore.activeHouseholdId
        let task = HouseholdTask(
            id: UUID(), name: "Fixture-only chore", description: "", room: nil,
            frequency: .unscheduled, estimatedMinutes: 5, difficulty: .easy, supplies: [], isActive: true
        )
        await dataStore.addCustomTask(task)

        let disk = TaskStore(directory: directory)
        let savedTasks = await disk.loadTasks(for: householdID, mirror: .all)
        XCTAssertEqual(savedTasks.map(\.id), [task.id])
        let hasCloudIndex = await disk.cloudMayHoldUndownloadedIndex()
        XCTAssertFalse(hasCloudIndex)

        await dataStore.ckSync.setup()
        XCTAssertFalse(dataStore.ckSync.isAvailable)
        XCTAssertEqual(dataStore.ckSync.syncError, "Household sharing is unavailable in this preview.")
    }

    func testOnboardingStartsWithFreshPreferencesEvenWhenCombinedWithDemo() throws {
        let directory = try temporaryDirectory()
        let demo = DebugAppFixture(arguments: ["-demo"]).makeDataStore(directory: directory)
        let onboarding = DebugAppFixture(arguments: ["-demo", "-onboarding"]).makeDataStore(directory: directory)
        defer {
            demo.defaults.removeObject(forKey: PrefKey.hasCompletedOnboarding)
            onboarding.defaults.removeObject(forKey: PrefKey.hasCompletedOnboarding)
            onboarding.defaults.removeObject(forKey: PrefKey.onboardingPlayerName)
        }

        XCTAssertTrue(demo.defaults.bool(forKey: PrefKey.hasCompletedOnboarding))
        XCTAssertFalse(onboarding.defaults.bool(forKey: PrefKey.hasCompletedOnboarding))
        onboarding.defaults.set("Alex", forKey: PrefKey.onboardingPlayerName)
        XCTAssertNil(demo.defaults.string(forKey: PrefKey.onboardingPlayerName))

        // The next launch of a mode reuses its suite, emptied.
        let relaunch = DebugAppFixture(arguments: ["-onboarding"]).makeDataStore(directory: directory)
        XCTAssertNil(relaunch.defaults.string(forKey: PrefKey.onboardingPlayerName))
    }
}
#endif
