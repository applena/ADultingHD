import XCTest
@testable import ADultingHD

/// Shared builders for unit tests. Prefer these to a per-file helper.
enum TestFixtures {
    /// A Gregorian calendar fixed to UTC, so date math doesn't depend on the
    /// machine's time zone.
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// Noon UTC on the given day.
    static func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    static func completion(
        taskId: UUID = UUID(),
        taskName: String = "Test Task",
        at date: Date = Date(),
        xp: Int = 20,
        streakBonus: Int = 0,
        profileId: UUID? = nil
    ) -> TaskCompletion {
        TaskCompletion(
            id: UUID(), taskId: taskId, taskName: taskName, completedAt: date,
            xpEarned: xp, streakBonus: streakBonus, notes: nil, profileId: profileId
        )
    }

    /// A scratch preferences suite standing in for `.standard`, so tests
    /// never read or change the developer's real settings. Emptied once per
    /// run; like `.standard`, it persists across stores within the run, so
    /// reload tests see what an earlier store saved.
    nonisolated(unsafe) static let defaults: UserDefaults = {
        let name = "net.shadowpuppet.ADultingHD.tests"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }()
}

extension DataStore {
    /// A store isolated from real preferences and the widget's App Group.
    /// `TaskStore()` already writes to a temporary directory under tests.
    @MainActor
    static func isolated(
        store: TaskStore = TaskStore(),
        invitationClient: HouseholdInvitationClient = .live,
        ckSync: CloudKitSync = .shared
    ) -> DataStore {
        DataStore(
            store: store, invitationClient: invitationClient,
            defaults: TestFixtures.defaults, widgetDefaults: nil, ckSync: ckSync
        )
    }
}
