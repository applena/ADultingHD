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
}
