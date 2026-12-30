import SwiftUI

/// Visible status capsule that is also the control for changing a supply's
/// stock.
struct SupplyStockMenu: View {
    let supply: String
    let stock: SupplyStock
    let onChange: (SupplyStock) -> Void

    var body: some View {
        Menu {
            Picker("Stock", selection: Binding(get: { stock }, set: { onChange($0) })) {
                ForEach(SupplyStock.allCases, id: \.self) { option in
                    Label(option.displayName, systemImage: option.icon).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: stock.icon)
                Text(stock.displayName)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Theme.supplyStockColor(stock).opacity(0.15), in: Capsule())
            .foregroundStyle(Theme.supplyStockColor(stock))
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("\(supply) stock")
        .accessibilityValue(stock.displayName)
        .accessibilityHint("Changes whether this supply is in stock, low, or out")
        .accessibilityIdentifier("supply-stock-\(supply)")
    }
}
