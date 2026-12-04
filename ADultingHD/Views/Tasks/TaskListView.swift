import SwiftUI

// MARK: - Navigation

enum TaskNavDestination: Hashable {
    case detail(HouseholdTask)
}

enum TaskTab: String, CaseIterable {
    case myTasks = "Tasks"
    case allTasks = "Add Task"
}

struct TaskListView: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(StoreManager.self) private var storeManager
    @State private var selectedTab: TaskTab = .myTasks
    /// `nil` means all rooms; an empty string means tasks without a room.
    @State private var selectedRoom: String?
    @State private var assigneeFilter: AssigneeFilter = .all
    @State private var searchText = ""
    @State private var showAddCustom = false
    @State private var showProUpgrade = false
    @State private var showDuplicateReview = false
    @State private var taskToDelete: HouseholdTask?
    @State private var showDoneTasks = false

    init(initialTab: TaskTab = .myTasks, initialRoom: String? = nil) {
        _selectedTab = State(initialValue: initialTab)
        _selectedRoom = State(initialValue: initialRoom)
    }

    private var canCreateCustomTask: Bool {
        storeManager.canCreateCustomTask(existingCount: dataStore.customTaskCount)
    }

    private var searchPrompt: String {
        selectedTab == .myTasks ? "Search tasks..." : "Search tasks to add..."
    }

    var body: some View {
        let supplySummary = dataStore.supplySummary
        return ZStack {
            ScreenBackground()

            VStack(spacing: 0) {
                taskHeader
                    .padding(.horizontal)
                    .padding(.top)
                    .padding(.bottom, 8)

                NavigationLink {
                    SuppliesView()
                } label: {
                    HStack {
                        Label("Supplies", systemImage: "basket.fill")
                        Spacer()
                        if supplySummary.attentionCount > 0 {
                            Text("\(supplySummary.attentionCount) need attention")
                                .font(.caption)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
                .accessibilityIdentifier("tasks-supplies-link")
                .accessibilityValue("\(supplySummary.lowCount) low, \(supplySummary.outCount) out of stock")

                Picker("View", selection: $selectedTab) {
                    ForEach(TaskTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .onChange(of: selectedTab) {
                    selectedRoom = nil
                }

                Group {
                    switch selectedTab {
                    case .myTasks:
                        myTasksList
                    case .allTasks:
                        catalogList
                    }
                }
                .rootTabScrollClearance()
            }
        }
        #if os(macOS)
        .searchable(text: $searchText, prompt: searchPrompt)
        #else
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField(searchPrompt, text: $searchText)
                        .textFieldStyle(.plain)
                        .accessibilityLabel(searchPrompt)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: 280)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
        }
        #endif
        .rootTabNavigation("Tasks")
        .navigationDestination(for: TaskNavDestination.self) { destination in
            switch destination {
            case .detail(let task):
                TaskDetailView(task: task)
            }
        }
        .sheet(isPresented: $showAddCustom) {
            AddTaskView()
        }
        .sheet(isPresented: $showProUpgrade) {
            ProUpgradeView()
        }
        .sheet(isPresented: $showDuplicateReview) {
            duplicateReview
        }
    }

    private var taskHeader: some View {
        let isCatalog = selectedTab == .allTasks
        return LandingHeader(
            eyebrow: isCatalog ? "Add Task" : nil,
            title: isCatalog ? "Add work that matches your home" : "Your quest log",
            subtitle: isCatalog
                ? "\(taskCatalog.count) ready-made tasks plus custom chores when the catalog is not specific enough."
                : "\(dataStore.activeTasks.count) active · \(dataStore.tasks.count - dataStore.activeTasks.count) paused · \(dataStore.dueTasks.count) due now.",
            icon: isCatalog ? "square.grid.2x2.fill" : "checklist",
            color: isCatalog ? Theme.levelPurple : Theme.accent
        )
        .accessibilityIdentifier("tasks-root-header")
    }

    // MARK: - My Tasks

    private var filteredTasks: [HouseholdTask] {
        var result = dataStore.tasks
        if let selectedRoom {
            result = result.filter { task in
                if selectedRoom.isEmpty { return HouseholdTask.normalizedRoom(task.room) == nil }
                return HouseholdTask.roomIdentity(task.room) == HouseholdTask.roomIdentity(selectedRoom)
            }
        }
        result = result.filter { $0.matches(assigneeFilter, currentProfileId: dataStore.profile.id) }
        if !searchText.isEmpty {
            result = result.filter {
                $0.name.localizedCaseInsensitiveContains(searchText) ||
                $0.description.localizedCaseInsensitiveContains(searchText)
            }
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var myTasksList: some View {
        List {
            roomFilter
            if dataStore.hasMultipleAssignees {
                assigneeFilterRow
            }

            if !TaskDuplicates.groups(in: dataStore.tasks).isEmpty {
                Section {
                    Button {
                        showDuplicateReview = true
                    } label: {
                        Label("Review possible duplicate chores", systemImage: "square.on.square")
                    }
                }
            }

            if filteredTasks.isEmpty {
                ContentUnavailableView {
                    Label(dataStore.tasks.isEmpty ? "No Tasks Yet" : "No Matching Tasks", systemImage: "checklist")
                } description: {
                    Text(dataStore.tasks.isEmpty ? "Browse the catalog to add tasks to your household." : "Try another assignee, room, or search.")
                } actions: {
                    if dataStore.tasks.isEmpty {
                        Button("Add a Task") {
                            if canCreateCustomTask { showAddCustom = true } else { showProUpgrade = true }
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Clear Filters") {
                            assigneeFilter = .all
                            selectedRoom = nil
                            searchText = ""
                        }
                    }
                }
            }

            let tasks = filteredTasks
            Section {
                ForEach(tasks.filter { !$0.isDoneOneTime }) { task in
                    TaskRow(task: task)
                        .taskRowActions(task) { taskToDelete = task }
                }
            }
            let doneTasks = tasks.filter(\.isDoneOneTime)
            if !doneTasks.isEmpty {
                Section {
                    DisclosureGroup("Done (\(doneTasks.count))", isExpanded: $showDoneTasks) {
                        ForEach(doneTasks) { task in
                            TaskRow(task: task)
                                .taskRowActions(task) { taskToDelete = task }
                        }
                    }
                }
            }
        }
        .confirmDeleteTask($taskToDelete)
        #if os(macOS)
        .listStyle(.inset)
        #endif
        .scrollContentBackground(.hidden)
    }

    private var duplicateReview: some View {
        NavigationStack {
            List {
                ForEach(Array(TaskDuplicates.groups(in: dataStore.tasks).enumerated()), id: \.offset) { entry in
                    Section(entry.element[0].name) {
                        ForEach(entry.element) { task in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(task.name)
                                    Text("\(task.room ?? "Around the house") · \(task.frequency.rawValue)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Remove", role: .destructive) {
                                    taskToDelete = task
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Possible duplicates")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showDuplicateReview = false }
                }
            }
            .confirmDeleteTask($taskToDelete)
        }
    }

    // MARK: - All Tasks Catalog

    private var existingTaskNames: Set<String> {
        Set(dataStore.tasks.map { $0.name.lowercased() })
    }

    private var filteredCatalog: [CatalogTask] {
        var result = taskCatalog
        if let selectedRoom {
            result = result.filter { task in
                if selectedRoom.isEmpty { return task.suggestedRoom == nil }
                return HouseholdTask.roomIdentity(task.suggestedRoom) == HouseholdTask.roomIdentity(selectedRoom)
            }
        }
        if !searchText.isEmpty {
            result = result.filter {
                $0.name.localizedCaseInsensitiveContains(searchText) ||
                $0.description.localizedCaseInsensitiveContains(searchText)
            }
        }
        return result
    }

    private var groupedCatalog: [(String, [CatalogTask])] {
        HouseholdTask.groupedByRoom(filteredCatalog, room: \.suggestedRoom)
    }

    private var catalogList: some View {
        List {
            roomFilter

            Section {
                Button {
                    if canCreateCustomTask {
                        showAddCustom = true
                    } else {
                        showProUpgrade = true
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .foregroundStyle(canCreateCustomTask ? Theme.accent : Theme.xpGold)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Create Custom Task")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            if canCreateCustomTask {
                                Text("Start with a name, then configure details if useful")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Upgrade to Pro for unlimited custom tasks")
                                    .font(.caption)
                                    .foregroundStyle(Theme.xpGold)
                            }
                        }
                        Spacer()
                        if canCreateCustomTask {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        } else {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.xpGold)
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            ForEach(groupedCatalog, id: \.0) { room, tasks in
                let category = TaskCategory.legacyFallback(for: room)
                Section {
                    ForEach(tasks) { catalogTask in
                        CatalogRow(
                            catalogTask: catalogTask,
                            alreadyAdded: existingTaskNames.contains(catalogTask.name.lowercased())
                        )
                    }
                } header: {
                    HStack {
                        Label(room, systemImage: category.icon)
                            .foregroundStyle(Theme.roomColor(room))
                        Spacer()
                        Text("\(tasks.count)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #endif
        .scrollContentBackground(.hidden)
    }

    // MARK: - Shared

    private var roomFilterOptions: [String] {
        let taskRooms = dataStore.tasks.compactMap { HouseholdTask.normalizedRoom($0.room) }
        let templateRooms = taskCatalog.compactMap(\.suggestedRoom)
        return HouseholdTask.distinctRooms((taskRooms + templateRooms).map { Optional($0) })
    }

    private var hasTasksWithoutRoom: Bool {
        dataStore.tasks.contains { HouseholdTask.normalizedRoom($0.room) == nil }
            || taskCatalog.contains { $0.suggestedRoom == nil }
    }

    private var roomFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FilterChip(label: "All", isSelected: selectedRoom == nil) {
                    selectedRoom = nil
                }
                if hasTasksWithoutRoom {
                    FilterChip(
                        label: "No Room",
                        icon: "square.dashed",
                        isSelected: selectedRoom == ""
                    ) {
                        selectedRoom = selectedRoom == "" ? nil : ""
                    }
                }
                ForEach(roomFilterOptions, id: \.self) { room in
                    FilterChip(
                        label: room,
                        icon: TaskCategory.legacyFallback(for: room).icon,
                        isSelected: HouseholdTask.roomIdentity(selectedRoom) == HouseholdTask.roomIdentity(room)
                    ) {
                        selectedRoom = HouseholdTask.roomIdentity(selectedRoom) == HouseholdTask.roomIdentity(room) ? nil : room
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    private var assigneeFilterRow: some View {
        Picker("Assignee", selection: $assigneeFilter) {
            Text("All").tag(AssigneeFilter.all)
            Text("Mine").tag(AssigneeFilter.mine)
            ForEach(dataStore.householdProfiles
                .filter { $0.id != dataStore.profile.id }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { member in
                Text(member.name).tag(AssigneeFilter.member(member.id))
            }
            Text("Unassigned").tag(AssigneeFilter.unassigned)
        }
        .pickerStyle(.menu)
    }

}

// MARK: - Task Row

struct TaskRow: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let task: HouseholdTask

    private var metadataLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 8))
    }

    private var assigneeName: String {
        if task.isPersonal || task.defaultAssigneeId == dataStore.profile.id { return dataStore.profile.name }
        return dataStore.householdProfiles.first { $0.id == task.defaultAssigneeId }?.name ?? "Unassigned"
    }

    private var rowStatusText: String {
        if !task.isActive { return "Paused" }
        if task.isDoneOneTime, let done = task.lastCompleted {
            return "Done \(done.formatted(.relative(presentation: .named)))"
        }
        return task.frequency.rawValue
    }

    var body: some View {
        let status = task.dueStatus()
        HStack(spacing: 8) {
            if task.isDoneOneTime {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Theme.successGreen)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Done")
            } else if task.isActive {
                CompleteTaskButton(task: task)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Complete \(task.name)")
            } else {
                // Paused: resumed from the row's swipe/context menu or detail.
                Image(systemName: "pause.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Paused")
            }

            NavigationLink(value: TaskNavDestination.detail(task)) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(task.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(task.isActive ? .primary : .secondary)
                                .strikethrough(!task.isActive, color: .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if task.isPersonal {
                                Image(systemName: "person.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Personal task")
                            }
                            if status.isDue && task.isActive {
                                Image(systemName: status.isOverdue ? "exclamationmark.circle.fill" : "clock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(status.isOverdue ? Theme.overdueRed : Theme.streakOrange)
                                    .accessibilityHidden(true)
                            }
                        }

                        // Stacks at accessibility sizes so nothing truncates.
                        metadataLayout {
                            Text(rowStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let room = task.room {
                                Text(room)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text("\(task.estimatedMinutes)m")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            if task.isActive, status.isOverdue {
                                Text("\(status.daysOverdue)d overdue")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Theme.overdueRed)
                            }
                        }
                        if dataStore.hasMultipleAssignees {
                            Label(assigneeName, systemImage: "person")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 4)

                    Text("+\(task.xpReward) XP")
                        .font(.caption)
                        .foregroundStyle(Theme.xpGold.opacity(0.8))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(task.isPersonal ? "Open \(task.name), personal task" : "Open \(task.name)")
            .accessibilityHint("View or edit task details")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Catalog Row

struct CatalogRow: View {
    @Environment(DataStore.self) private var dataStore
    let catalogTask: CatalogTask
    let alreadyAdded: Bool
    @State private var justAdded = false

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(catalogTask.name)
                    .font(.body.weight(.medium))

                Text(catalogTask.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                TaskMetadataRow(frequency: catalogTask.suggestedFrequency, difficulty: catalogTask.difficulty, estimatedMinutes: catalogTask.estimatedMinutes)
            }

            Spacer()

            if alreadyAdded || justAdded {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.successGreen)
                    .imageScale(.large)
            } else {
                Button {
                    let task = catalogTask.toHouseholdTask()
                    Task { await dataStore.addCustomTask(task) }
                    withAnimation { justAdded = true }
                    FeedbackManager.taskCompleted()
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .foregroundStyle(Theme.accent)
                        .imageScale(.large)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add \(catalogTask.name)")
                .accessibilityHint("Adds this task to your quest log")
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Task Metadata Row

struct TaskMetadataRow: View {
    let frequency: TaskFrequency
    let difficulty: Difficulty
    let estimatedMinutes: Int

    var body: some View {
        HStack(spacing: 8) {
            Label(frequency.rawValue, systemImage: frequency.icon)
                .font(.caption)
                .foregroundStyle(.secondary)

            Label(difficulty.label, systemImage: difficulty.icon)
                .font(.caption)
                .foregroundStyle(Theme.difficultyColor(difficulty))

            Text("\(estimatedMinutes)m")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}


// MARK: - Filter Chip

struct FilterChip: View {
    let label: String
    var icon: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.caption) }
                Text(label).font(.caption)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(isSelected ? Theme.accentFill : Color.secondary.opacity(0.12), in: Capsule())
            .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}
