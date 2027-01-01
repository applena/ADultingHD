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
        let directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("ADultingHDFixtures", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        // One suite per mode, emptied here, so launches don't pile up `.plist` files.
        let suite = "net.shadowpuppet.ADultingHD.Fixture.\(startsOnboarding ? "onboarding" : "demo")"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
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
