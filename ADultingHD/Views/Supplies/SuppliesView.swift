import SwiftUI

enum SupplySortMode: String, CaseIterable {
    case byStatus = "By Status"
    case byName = "A-Z"
    case byRoom = "By Room"
}

struct SuppliesView: View {
    @Environment(DataStore.self) private var dataStore
    @State private var searchText = ""
    @State private var sortMode: SupplySortMode = .byStatus

    private typealias SupplyEntry = (name: String, tasks: [HouseholdTask], stock: SupplyStock)

    private var allEntries: [SupplyEntry] {
        let stockMap = dataStore.supplyStock
        let all = dataStore.allSupplies
        let entries: [SupplyEntry]
        if searchText.isEmpty {
            entries = all.map { (name: $0.key, tasks: $0.value, stock: stockMap[$0.key] ?? .inStock) }
        } else {
            entries = all
                .filter { $0.key.localizedCaseInsensitiveContains(searchText) }
                .map { (name: $0.key, tasks: $0.value, stock: stockMap[$0.key] ?? .inStock) }
        }
        return entries.sorted { $0.name < $1.name }
    }

    private var partitionedByStatus: (attention: [SupplyEntry], inStock: [SupplyEntry]) {
        var attention: [SupplyEntry] = []
        var inStock: [SupplyEntry] = []
        for entry in allEntries {
            if entry.stock == .inStock {
                inStock.append(entry)
            } else {
                attention.append(entry)
            }
        }
        attention.sort { $0.stock.sortOrder < $1.stock.sortOrder }
        return (attention, inStock)
    }

    private var suppliesByRoom: [(String, [SupplyEntry])] {
        HouseholdTask.groupedByRoom(allEntries) { $0.tasks.first?.room }
    }

    var body: some View {
        let summary = dataStore.supplySummary
        return List {
            Section {
                LandingHeader(
                    eyebrow: nil,
                    title: "Keep the quest kit stocked",
                    subtitle: "\(allEntries.count) supplies across \(dataStore.activeTasks.count) active tasks.",
                    icon: "basket.fill",
                    color: Theme.coral
                )
                .accessibilityIdentifier("supplies-root-header")
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                VStack(spacing: 12) {
                    HStack(spacing: 10) {
                        MetricPill(
                            title: "Low",
                            value: "\(summary.lowCount)",
                            icon: "exclamationmark.triangle.fill",
                            color: Theme.streakOrange
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)

                        MetricPill(
                            title: "Out",
                            value: "\(summary.outCount)",
                            icon: "xmark.circle.fill",
                            color: Theme.warningRed
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    HStack {
                        Text("Group supplies")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Sort supplies", selection: $sortMode) {
                            ForEach(SupplySortMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                    }

                    if !summary.shoppingList.isEmpty {
                        NavigationLink {
                            ShoppingListView()
                        } label: {
                            HStack {
                                Label("Open Shopping List", systemImage: "list.bullet.clipboard.fill")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text("\(summary.shoppingList.count)")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Theme.warningRed.opacity(0.15), in: Capsule())
                            }
                            .foregroundStyle(Theme.warningRed)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("supplies-shopping-list-button")
                        .accessibilityLabel("Shopping list")
                        .accessibilityValue("\(summary.lowCount) low, \(summary.outCount) out of stock")
                    }
                }
            }

            switch sortMode {
            case .byStatus:
                statusGroupedContent
            case .byName:
                alphabeticalContent
            case .byRoom:
                roomGroupedContent
            }
        }
        .rootTabScrollClearance()
        #if os(macOS)
        .listStyle(.inset)
        .searchable(text: $searchText, prompt: "Search supplies...")
        .navigationTitle("Supplies")
        #else
        .scrollContentBackground(.hidden)
        .background { ScreenBackground() }
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search supplies...", text: $searchText)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Search supplies")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: 280)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
        }
        #endif
        .rootTabNavigation("Supplies")
    }

    // MARK: - By Status

    @ViewBuilder
    private var statusGroupedContent: some View {
        let partitioned = partitionedByStatus
        if !partitioned.attention.isEmpty {
            Section {
                ForEach(partitioned.attention, id: \.name) { entry in
                    SupplyRow(supply: entry.name, tasks: entry.tasks, stock: entry.stock)
                }
            } header: {
                HStack {
                    Text("Needs Attention")
                    Spacer()
                    Text("\(partitioned.attention.count)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }

        Section {
            ForEach(partitioned.inStock, id: \.name) { entry in
                SupplyRow(supply: entry.name, tasks: entry.tasks, stock: entry.stock)
            }
        } header: {
            HStack {
                Text("In Stock")
                Spacer()
                Text("\(partitioned.inStock.count)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Alphabetical

    private var alphabeticalContent: some View {
        ForEach(allEntries, id: \.name) { entry in
            SupplyRow(supply: entry.name, tasks: entry.tasks, stock: entry.stock)
        }
    }

    // MARK: - By Room

    @ViewBuilder
    private var roomGroupedContent: some View {
        ForEach(suppliesByRoom, id: \.0) { room, supplies in
            let category = TaskCategory.legacyFallback(for: room)
            Section {
                ForEach(supplies, id: \.name) { entry in
                    SupplyRow(supply: entry.name, tasks: entry.tasks, stock: entry.stock)
                }
            } header: {
                HStack {
                    Label(room, systemImage: category.icon)
                        .foregroundStyle(Theme.roomColor(room))
                    Spacer()
                    Text("\(supplies.count)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Supply Row

struct SupplyRow: View {
    @Environment(DataStore.self) private var dataStore
    let supply: String
    let tasks: [HouseholdTask]
    let stock: SupplyStock

    var body: some View {
        DisclosureGroup {
            ForEach(tasks) { task in
                HStack(spacing: 8) {
                    Image(systemName: task.category.icon)
                        .foregroundStyle(Theme.roomColor(task.room))
                        .frame(width: 20)
                    Text(task.name)
                        .font(.subheadline)
                    Spacer()
                    Text(task.frequency.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(supply)
                    .font(.body)

                Spacer()

                Text("\(tasks.count) tasks")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                stockMenu
            }
        }
        .swipeActions(edge: .trailing) {
            let target: SupplyStock = stock == .inStock ? .low : .inStock
            Button {
                setStock(target)
            } label: {
                Label(target == .low ? "Mark Low" : "Restocked", systemImage: target.icon)
            }
            .tint(Theme.supplyStockColor(target))
        }
    }

    /// Visible status capsule that is also the control for changing stock.
    private var stockMenu: some View {
        Menu {
            Picker("Stock", selection: Binding(get: { stock }, set: { setStock($0) })) {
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
    }

    private func setStock(_ newValue: SupplyStock) {
        Task { await dataStore.setSupplyStock(supply, stock: newValue) }
    }
}

// MARK: - Supply Stock Sort Order

extension SupplyStock {
    var sortOrder: Int {
        switch self {
        case .out: 0
        case .low: 1
        case .inStock: 2
        }
    }
}

// MARK: - Shopping List

struct ShoppingListView: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(StoreManager.self) private var storeManager

    var body: some View {
        let shoppingList = dataStore.supplySummary.shoppingList
        return List {
            if shoppingList.isEmpty {
                Text("All stocked up!")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(shoppingList, id: \.self) { supply in
                    let stock = dataStore.supplyStock[supply] ?? .out
                    HStack {
                        Image(systemName: stock == .out ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(stock == .out ? Theme.warningRed : Theme.streakOrange)
                        Text(supply)
                        Spacer()
                        Button {
                            Task { await dataStore.setSupplyStock(supply, stock: .inStock) }
                        } label: {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(Theme.successGreen)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Mark \(supply) restocked")
                    }
                }
            }
        }
        .navigationTitle("Shopping List")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !shoppingList.isEmpty && storeManager.unlocks(.shoppingList) {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: Self.shareText(for: shoppingList))
                }
            }
        }
    }

    private static func shareText(for shoppingList: [String]) -> String {
        "Shopping List:\n" + shoppingList.map { "- \($0)" }.joined(separator: "\n")
    }
}
