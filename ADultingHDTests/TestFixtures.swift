import os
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
        profileId: UUID? = nil,
        householdId: UUID? = nil
    ) -> TaskCompletion {
        var completion = TaskCompletion(
            id: UUID(), taskId: taskId, taskName: taskName, completedAt: date,
            xpEarned: xp, streakBonus: streakBonus, notes: nil, profileId: profileId
        )
        completion.householdId = householdId
        return completion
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

    private static let scratchCount = OSAllocatedUnfairLock(initialState: 0)

    /// An empty preferences suite no other caller in this test process has.
    /// Names count up from 0, so each run reuses the last one's `.plist` files
    /// instead of adding more to the developer's Mac.
    static func scratchPreferences() -> (name: String, values: UserDefaults) {
        let number = scratchCount.withLock { count in
            defer { count += 1 }
            return count
        }
        let name = "net.shadowpuppet.ADultingHD.tests.scratch-\(number)"
        let values = UserDefaults(suiteName: name)!
        values.removePersistentDomain(forName: name)
        return (name, values)
    }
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

extension TestFixtures {
    /// One local household, active, with a single member.
    static func householdIndex(named name: String) -> HouseholdIndex {
        let household = Household.newLocal(name: name, members: [UserProfile()])
        return HouseholdIndex(households: [household], activeHouseholdId: household.id,
                              schemaVersion: HouseholdIndex.currentSchemaVersion)
    }
}

extension XCTestCase {
    /// An empty directory removed when the test ends.
    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// An active daily chore with no room.
    func chore(_ name: String, personal: Bool = false, supplies: [String] = []) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: nil, frequency: .daily,
            estimatedMinutes: 10, difficulty: .easy, supplies: supplies, isActive: true
        )
        task.isPersonal = personal
        return task
    }

    /// Empty preferences for one test.
    func freshPreferences() throws -> UserDefaults {
        TestFixtures.scratchPreferences().values
    }
}
