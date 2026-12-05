import XCTest
@testable import ADultingHD

@MainActor
final class ProTierTests: XCTestCase {
    private let me = UUID()
    private let housemate = UUID()

    private func task(_ name: String, createdBy: UUID? = nil, templateID: String? = nil) -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(), name: name, description: "", room: nil, frequency: .weekly,
            estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true
        )
        task.createdBy = createdBy
        task.templateID = templateID
        return task
    }

    func testSeasonalSuggestionsAndOneCustomTaskStayUnderTheFreeLimit() {
        var tasks = seasonalSuggestions.prefix(4).map { $0.toTask() }
        tasks.append(task("Water the ferns", createdBy: me))
        let count = DataStore.customTaskCount(tasks, by: me, inOwnHousehold: true)
        XCTAssertEqual(count, 1)
        XCTAssertLessThan(count, StoreManager.freeCustomTaskLimit)
    }

    func testLegacyTaskMatchingATemplateNameLooselyDoesNotCount() {
        // Predates createdBy and templateID; only its name says it came from
        // the catalog, in a different case and with stray spaces.
        let legacy = task("  \(taskCatalog[0].name.uppercased()) ")
        XCTAssertEqual(DataStore.customTaskCount([legacy], by: me, inOwnHousehold: true), 0)
    }

    func testRenamedTemplateTaskDoesNotCount() {
        var renamed = taskCatalog[0].toHouseholdTask()
        renamed.name = "My own name for it"
        renamed.createdBy = me
        XCTAssertEqual(DataStore.customTaskCount([renamed], by: me, inOwnHousehold: true), 0)
    }

    func testHousemateTasksDoNotCountAgainstTheJoiner() {
        let tasks = [
            task("Their chore", createdBy: housemate),
            task("Synced chore without a creator"),
            task("My chore", createdBy: me),
        ]
        XCTAssertEqual(DataStore.customTaskCount(tasks, by: me, inOwnHousehold: false), 1)
    }

    func testOlderTasksFallBackToTheNameCheckInYourOwnHousehold() {
        let tasks = [task(taskCatalog[0].name), task("Something I typed")]
        XCTAssertEqual(DataStore.customTaskCount(tasks, by: me, inOwnHousehold: true), 1)
    }

    func testTemplateAndCreatorSurviveEncodingAndCloudMerge() throws {
        let local = task("Mine", createdBy: me, templateID: "catalog:Mine")
        let decoded = try JSONDecoder().decode(HouseholdTask.self, from: JSONEncoder().encode(local))
        XCTAssertEqual(decoded.createdBy, me)
        XCTAssertEqual(decoded.templateID, "catalog:Mine")

        var fromCloud = local
        fromCloud.createdBy = nil
        fromCloud.templateID = nil
        let merged = CloudMerge.mergeCloudTasks([fromCloud], preserving: [local], completions: [])
        XCTAssertEqual(merged.first?.createdBy, me)
        XCTAssertEqual(merged.first?.templateID, "catalog:Mine")
    }

    func testPaywallCountsComeFromData() {
        XCTAssertEqual(ProFeature.achievements.title, "All \(allAchievements.count) Achievements")
        let heroes = avatarShopItems.filter { $0.tier == .hero }.count
        XCTAssertTrue(ProFeature.heroAvatars.detail.hasPrefix("\(heroes) hero"))
    }

    func testTipsOnlyNameWhatThisPlayerCanFind() {
        let free = GameTip.available(isPro: false).map(\.text)
        XCTAssertFalse(free.contains { $0.contains("Seasonal") })
        let pro = GameTip.available(isPro: true).map(\.text)
        XCTAssertTrue(pro.contains { $0.contains("Seasonal") })
        XCTAssertFalse(pro.contains { $0.contains("unlock with Pro") })
        for tip in GameTip.all.map(\.text) {
            XCTAssertFalse(tip.contains("All Tasks tab"))
            XCTAssertFalse(tip.contains("Crown"))
            XCTAssertFalse(tip.contains("hats"))
        }
    }
}
