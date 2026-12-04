import Foundation

/// Raw values are stored in supply_stock.json: never change them. UI text
/// comes from `displayName`.
enum SupplyStock: String, Codable, CaseIterable {
    case inStock = "In Stock"
    case low = "Low"
    case out = "Out"

    var displayName: String {
        switch self {
        case .inStock: "In Stock"
        case .low: "Low"
        case .out: "Out"
        }
    }

    var icon: String {
        switch self {
        case .inStock: "checkmark.circle.fill"
        case .low: "exclamationmark.triangle.fill"
        case .out: "xmark.circle.fill"
        }
    }

}

/// Stock counts and the shopping list for the supplies the Supplies screen
/// lists. Stored stock is kept for supplies no active task uses any more
/// (so re-enabling a task restores it), but it must not be counted.
struct SupplySummary: Equatable {
    let lowCount: Int
    let outCount: Int
    let shoppingList: [String]

    var attentionCount: Int { lowCount + outCount }

    init(stock: [String: SupplyStock], listedSupplies: some Sequence<String>) {
        var low = 0, out = 0
        var list: [String] = []
        for supply in Set(listedSupplies) {
            switch stock[supply] ?? .inStock {
            case .low: low += 1; list.append(supply)
            case .out: out += 1; list.append(supply)
            case .inStock: break
            }
        }
        lowCount = low
        outCount = out
        shoppingList = list.sorted()
    }
}
