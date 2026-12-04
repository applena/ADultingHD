import Foundation

/// Keys for values stored in the shared `UserDefaults`. A typo at any call
/// site silently disables the gate it controls, so every key read outside
/// `@AppStorage` should route through here.
enum PrefKey {
    static let householdSharingEnabled = "householdSharingEnabled"
    static let hasCompletedOnboarding = "hasCompletedOnboarding"
    static let lastKnownPro = "lastKnownPro"
    static let taskDueAlertsEnabled = "taskDueAlertsEnabled"
    static let onboardingPlayerName = "onboardingPlayerName"
    /// The onboarding step to resume after a relaunch mid-setup.
    static let onboardingStep = "onboardingStep"
    /// Set when onboarding ends; the dashboard then coaches the first
    /// completion and explains XP, streak, and level once.
    static let firstChoreCoachPending = "firstChoreCoachPending"
    static let inviteCardDismissed = "inviteCardDismissed"
    static let householdsLayoutMigratedV2 = "householdsLayoutMigratedV2"
    static let defaultHouseholdId = "defaultHouseholdId"
    static let showSeasonalSection = "showSeasonalSection"
    static let streakReminderEnabled = "streakReminderEnabled"
    static let streakReminderHour = "streakReminderHour"
    static let streakReminderMinute = "streakReminderMinute"

    /// Puts onboarding back to a fresh install's state.
    static func clearOnboardingState(_ defaults: UserDefaults) {
        for key in [hasCompletedOnboarding, onboardingPlayerName, onboardingStep,
                    firstChoreCoachPending, inviteCardDismissed] {
            defaults.removeObject(forKey: key)
        }
    }
}

#if DEBUG
/// Debug-only launch arguments used by UI tests and screenshots.
enum LaunchArgument {
    /// Load the in-memory demo household instead of saved data.
    static var demo: Bool { ProcessInfo.processInfo.arguments.contains("-demo") }
    /// Start onboarding from a fresh install's state.
    static var onboarding: Bool { ProcessInfo.processInfo.arguments.contains("-onboarding") }
}
#endif

extension ProcessInfo {
    /// The app is hosting XCTest. Production code uses this only to keep
    /// tests away from real Documents, iCloud, and CloudKit.
    var isRunningUnitTests: Bool {
        environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
            || NSClassFromString("XCTest.XCTestCase") != nil
    }
}
