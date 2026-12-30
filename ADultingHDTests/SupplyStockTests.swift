import XCTest
@testable import ADultingHD

final class SupplyStockTests: XCTestCase {
    func testSummaryCountsOnlyListedSupplies() {
        let stock: [String: SupplyStock] = [
            "Dish soap": .low,      // used by an active task
            "Bleach": .out,         // only used by a paused task: not listed
            "Mop pads": .low,       // task deleted: not listed
            "Sponge": .inStock,
        ]
        let summary = SupplySummary(stock: stock, listedSupplies: ["Dish soap", "Sponge", "Rags"])

        XCTAssertEqual(summary.lowCount, 1)
        XCTAssertEqual(summary.outCount, 0)
        XCTAssertEqual(summary.attentionCount, 1)
        XCTAssertEqual(summary.shoppingList, ["Dish soap"])

        // Stored stock is untouched, so re-listing the paused task's supply restores it.
        let restored = SupplySummary(stock: stock, listedSupplies: ["Dish soap", "Bleach"])
        XCTAssertEqual(restored.shoppingList, ["Bleach", "Dish soap"])
        XCTAssertEqual(restored.outCount, 1)
    }

    /// Task details can edit a paused task's supplies: the level is kept, but
    /// only joins the shopping list once the task is resumed.
    @MainActor
    func testPausedOnlySupplyIsEditableButListedOnlyAfterResuming() async throws {
        let root = try temporaryDirectory()
        let data = DataStore.isolated(store: TaskStore(directory: root))
        await data.load()
        let task = HouseholdTask(
            id: UUID(), name: "Clean grout", description: "", room: "Bathroom",
            frequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
            supplies: ["Grout brush"], isActive: false
        )
        await data.addCustomTask(task)

        await data.setSupplyStock("Grout brush", stock: .out)
        XCTAssertEqual(data.supplyStock["Grout brush"], .out)
        XCTAssertFalse(data.supplySummary.shoppingList.contains("Grout brush"))

        let relaunched = DataStore.isolated(store: TaskStore(directory: root))
        await relaunched.load()
        XCTAssertEqual(relaunched.supplyStock["Grout brush"], .out)
        await relaunched.toggleTask(try XCTUnwrap(relaunched.tasks.first { $0.id == task.id }))
        XCTAssertTrue(relaunched.supplySummary.shoppingList.contains("Grout brush"))
    }
}
