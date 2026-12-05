import XCTest
@testable import ADultingHD

/// Rules the unit suite didn't cover before #109: schedule summaries, avatar
/// purchases, the full level-title ladder, and the move to the
/// per-household file layout.
@MainActor
final class CoverageGapTests: XCTestCase {
    private func task(_ frequency: TaskFrequency) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: "Test", description: "", room: "Kitchen",
            frequency: frequency, estimatedMinutes: 10, difficulty: .easy,
            supplies: [], isActive: true
        )
    }

    // MARK: - scheduleSummary

    func testScheduleSummaryPerFrequency() {
        XCTAssertNil(task(.daily).scheduleSummary)

        var weekly = task(.weekly)
        XCTAssertNil(weekly.scheduleSummary, "No weekday picked yet")
        weekly.scheduledWeekdays = [Weekday.friday.rawValue, Weekday.monday.rawValue]
        let days = Weekday.label(for: weekly.scheduledWeekdays)
        XCTAssertEqual(weekly.scheduleSummary, days)

        var twice = task(.twiceWeekly)
        twice.scheduledWeekdays = weekly.scheduledWeekdays
        XCTAssertEqual(twice.scheduleSummary, days)

        var biweekly = task(.biweekly)
        biweekly.scheduledWeekdays = weekly.scheduledWeekdays
        XCTAssertEqual(biweekly.scheduleSummary, "every other \(days)")

        for frequency in [TaskFrequency.monthly, .quarterly, .semiannually] {
            var monthly = task(frequency)
            XCTAssertNil(monthly.scheduleSummary)
            monthly.scheduledDayOfMonth = 15
            XCTAssertEqual(monthly.scheduleSummary, "day 15", "\(frequency)")
        }

        var yearly = task(.yearly)
        yearly.scheduledDayOfMonth = 4
        XCTAssertNil(yearly.scheduleSummary, "Day without a month")
        yearly.scheduledMonth = 7
        XCTAssertEqual(yearly.scheduleSummary, "\(shortMonthName(7)) 4")
    }

    func testUnscheduledSummaryIsTheOneOffDate() {
        var oneOff = task(.unscheduled)
        XCTAssertNil(oneOff.scheduleSummary)
        let date = TestFixtures.date(2026, 3, 9)
        oneOff.scheduledOverrideDate = date
        XCTAssertEqual(oneOff.scheduleSummary, date.formatted(date: .abbreviated, time: .omitted))
    }

    func testShortMonthNameRejectsOutOfRange() {
        XCTAssertEqual(shortMonthName(0), "")
        XCTAssertEqual(shortMonthName(13), "")
        XCTAssertFalse(shortMonthName(12).isEmpty)
    }

    // MARK: - purchaseAvatarItem

    private func store() -> DataStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return DataStore.isolated(store: TaskStore(directory: root))
    }

    func testPurchaseSpendsCoinsOwnsAndEquips() async throws {
        let data = store()
        await data.load()
        let cat = try XCTUnwrap(avatarShopItems.first { $0.id == "cat" })
        data.profile.coins = cat.cost + 5

        await data.purchaseAvatarItem(cat)

        XCTAssertEqual(data.profile.coins, 5)
        XCTAssertTrue(data.profile.avatarState.owns("cat"))
        XCTAssertEqual(data.profile.avatarState.equipped(slot: .character), "cat")
    }

    func testPurchaseWithoutEnoughCoinsChangesNothing() async throws {
        let data = store()
        await data.load()
        let cat = try XCTUnwrap(avatarShopItems.first { $0.id == "cat" })
        data.profile.coins = cat.cost - 1

        await data.purchaseAvatarItem(cat)

        XCTAssertEqual(data.profile.coins, cat.cost - 1)
        XCTAssertFalse(data.profile.avatarState.owns("cat"))
        XCTAssertEqual(data.profile.avatarState.equipped(slot: .character), "person")
    }

    // MARK: - Levels

    /// Total XP to reach `level`: level L needs L*(L+1)/2 * 100.
    private func xp(forLevel level: Int) -> Int { level * (level + 1) / 2 * 100 }

    func testLevelTitleLadderBoundaries() {
        let ladder: [(level: Int, title: String)] = [
            (0, "Rookie Roommate"), (1, "Tidy Trainee"), (3, "Tidy Trainee"),
            (4, "Chore Champion"), (7, "Chore Champion"), (8, "Domestic Dynamo"),
            (12, "Domestic Dynamo"), (13, "Household Hero"), (19, "Household Hero"),
            (20, "Adulting Apprentice"), (30, "Adulting Adept"), (45, "Adulting Expert"),
            (65, "Adulting Master"), (99, "Adulting Master"), (100, "Adulting Legend"),
        ]
        var profile = UserProfile()
        for (level, title) in ladder {
            profile.totalXP = xp(forLevel: level)
            XCTAssertEqual(profile.level, level)
            XCTAssertEqual(profile.levelTitle, title, "level \(level)")
            profile.totalXP -= 1
            XCTAssertEqual(profile.level, max(level - 1, 0), "one XP short of \(level)")
        }
    }

    // MARK: - Households layout migration

    func testLegacyFlatFilesMoveIntoTheDefaultHousehold() async throws {
        let defaults = TestFixtures.defaults
        defaults.removeObject(forKey: PrefKey.householdsLayoutMigratedV2)
        defaults.removeObject(forKey: PrefKey.defaultHouseholdId)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let legacy = task(.daily)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([legacy]).write(to: root.appendingPathComponent("tasks.json"))
        try encoder.encode(["Dish soap": SupplyStock.low]).write(to: root.appendingPathComponent("supply_stock.json"))

        let data = DataStore.isolated(store: TaskStore(directory: root))
        await data.load()

        XCTAssertTrue(defaults.bool(forKey: PrefKey.householdsLayoutMigratedV2))
        XCTAssertEqual(data.householdIndex.households.count, 1)
        XCTAssertEqual(data.activeHouseholdId.uuidString, defaults.string(forKey: PrefKey.defaultHouseholdId))
        XCTAssertEqual(data.tasks.map(\.id), [legacy.id])
        XCTAssertEqual(data.supplyStock["Dish soap"], .low)
        XCTAssertTrue(data.householdIndex.households[0].members.contains { $0.id == data.profile.id })
    }
}
