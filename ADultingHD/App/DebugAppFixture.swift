#if DEBUG
import Foundation

/// A fresh, editable workspace for each screenshot or UI-test launch.
struct DebugAppFixture {
    let startsOnboarding: Bool
    let previewsInvitation: Bool
    let failsFirstInvitationFetch: Bool
    let isEnabled: Bool

    init(arguments: [String]) {
        startsOnboarding = arguments.contains("-onboarding")
        previewsInvitation = arguments.contains("-household-invitation-preview")
        failsFirstInvitationFetch = previewsInvitation && arguments.contains("-household-invitation-fail-once")
        isEnabled = startsOnboarding || previewsInvitation || arguments.contains("-demo")
    }

    @MainActor
    func makeDataStore(directory: URL? = nil) -> DataStore {
        precondition(isEnabled)
        let launchID = UUID().uuidString
        let directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ADultingHDFixtures", isDirectory: true)
            .appendingPathComponent(launchID, isDirectory: true)
        let defaults = UserDefaults(suiteName: "net.shadowpuppet.ADultingHD.Fixture.\(launchID)")!
        defaults.set(!startsOnboarding, forKey: PrefKey.hasCompletedOnboarding)
        let cloud = CloudKitSync.makeOfflineFixture()
        return DataStore(
            store: TaskStore(directory: directory),
            invitationClient: previewsInvitation
                ? HouseholdInvitationPreview.makeClient(failOnce: failsFirstInvitationFetch)
                : .cloudKit(cloud),
            defaults: defaults,
            widgetDefaults: nil,
            ckSync: cloud
        )
    }
}
#endif
