import SwiftUI

// MARK: - Tips

/// A daily tip. Each names something the player can actually find:
/// `proOnly` tips are hidden from free players, `freeOnly` from Pro.
struct GameTip {
    let text: String
    var proOnly = false
    var freeOnly = false

    static let all: [GameTip] = [
        GameTip(text: "Clear all your due tasks in a day to earn a 25 XP bonus!"),
        GameTip(text: "Finish every chore due this week for a 75 XP consistency bonus."),
        GameTip(text: "Finish every chore due this month and you'll earn a 150 XP bonus."),
        GameTip(text: "Keep your streak alive! Each streak day adds bonus XP per task, up to +50."),
        GameTip(text: "Open a task and tap Mark Complete to read what's involved before you finish."),
        GameTip(text: "To add notes, open a task and tap Mark Complete."),
        GameTip(text: "Open a task and tap Schedule to change how often it's due."),
        GameTip(text: "Coins are earned alongside XP. Spend them on new animals in the Avatar Shop!"),
        GameTip(text: "Reach level 5 to unlock the Panda in the Avatar Shop."),
        GameTip(text: "Hero avatars like Chef Cat unlock with Pro.", freeOnly: true),
        GameTip(text: "Hero avatars unlock as you level up. Check the Avatar Shop!", proOnly: true),
        GameTip(text: "Complete 5 tasks in one day to unlock the \"Productive Day\" achievement."),
        GameTip(text: "Your streak resets if you skip a day. Don't break the chain!"),
        GameTip(text: "Higher-difficulty tasks earn more XP. Challenge yourself!"),
        GameTip(text: "Less-frequent tasks (monthly, quarterly) earn extra XP per completion."),
        GameTip(text: "Open Tasks → Add Task to browse ideas for your list."),
        GameTip(text: "You can create your own tasks from Tasks → Add Task."),
        GameTip(text: "Check Supplies in the Tasks tab to track what cleaning products you need."),
        GameTip(text: "Longer tasks earn a time bonus: every 10 minutes adds +2 XP."),
        GameTip(text: "Complete a scheduled task before it's due to unlock the Early Bird achievement."),
        GameTip(text: "Turn on Seasonal Task Suggestions in Settings for ideas for the current season!", proOnly: true),
    ]

    /// The tips this player can act on.
    static func available(isPro: Bool) -> [GameTip] {
        all.filter { isPro ? !$0.freeOnly : !$0.proOnly }
    }
}

struct DashboardView: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(StoreManager.self) private var storeManager
    @AppStorage(PrefKey.showSeasonalSection) private var showSeasonalSection = false
    @State private var showAddTask = false
    @State private var showProUpgrade = false
    @State private var selectedTask: HouseholdTask?
    @State private var selectedRoom: String?
    @State private var showAllDue = false
    @State private var showOnlyMine = false
    private static let collapsedDueCount = 10

    private var seasonalSectionVisible: Bool { storeManager.unlocks(.seasonal) && showSeasonalSection }

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return "Good morning!"
        case 12..<17: return "Good afternoon!"
        case 17..<21: return "Good evening!"
        default: return "Night owl mode!"
        }
    }

    private var subtitle: String {
        let due = dataStore.dueTasks.count
        let overdue = dataStore.overdueTasks.count
        let streak = dataStore.profile.currentStreak
        if due == 0 { return "All caught up — you're crushing it!" }
        if overdue > 0 { return "\(overdue) overdue — \(overdue == 1 ? "it's" : "they're") been waiting the longest." }
        if streak >= 7 { return "\(streak)-day streak! Keep it going." }
        if due > 5 { return "\(due) quests ready to conquer." }
        return "You've got \(due) tasks to tackle. You got this!"
    }

    private var currentTip: String {
        let day = Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 0
        let tips = GameTip.available(isPro: storeManager.isPro)
        return tips[day % tips.count].text
    }

    var body: some View {
        ZStack {
            Theme.onboardingTwilightBackground
                .ignoresSafeArea()
            ScrollView {
                homeContent
            }
            .rootTabScrollClearance()
        }
        .foregroundStyle(Theme.cream)
        .rootTabNavigation("")
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HouseholdSwitcher()
            }
        }
        #endif
        .sheet(isPresented: $showAddTask) {
            AddTaskView()
        }
        .sheet(isPresented: $showProUpgrade) {
            ProUpgradeView()
        }
        .navigationDestination(item: $selectedTask) { task in
            TaskDetailView(task: task)
        }
    }

    // MARK: - Layout

    private var homeContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            homeHeader
            householdMembersIndicator
            progressCard
            FirstChoreCoachCard()
            questSection
            addTaskButton
            InviteSomeoneCard()
            completedTasksSection
            tipBanner
            if seasonalSectionVisible { seasonalSection }
        }
        #if os(macOS)
        .frame(maxWidth: 680)
        .padding(20)
        #else
        .padding()
        #endif
    }

    /// Reads the due and anytime lists once per render; both are derived
    /// from every task's next occurrence.
    @ViewBuilder
    private var questSection: some View {
        let due = dataStore.dueTasks
        let anytime = dataStore.anytimeTasks
        // Chips come from the tasks Home actually lists, so every chip
        // leads to at least one task.
        let rooms = HouseholdTask.distinctRooms((due + anytime).map(\.room))
        questFilterRow(rooms: rooms)
            // Once the selected room has no listed task left, its chip is gone:
            // drop the filter rather than showing "caught up" under no chip.
            // Re-picking the spelling from the list keeps the chip's == match.
            .onChange(of: rooms) { _, rooms in
                guard let selectedRoom else { return }
                self.selectedRoom = rooms.first { HouseholdTask.isSameRoom($0, selectedRoom) }
            }
        homeQuestList(due: applyingHomeFilters(due), anytime: applyingHomeFilters(anytime))
    }

    private var homeHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(greeting)
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(Theme.cream.opacity(0.68))
        }
        .accessibilityIdentifier("home-root-header")
    }

    @ViewBuilder
    private var householdMembersIndicator: some View {
        if let newestJoin = dataStore.householdActivityFeed.first(where: {
            if case .joinedHousehold = $0.event { return true }
            return false
        }) {
            Label(newestJoin.displayTitle, systemImage: "person.crop.circle.badge.checkmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.cream)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.onTwilightSuccess.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
        } else if dataStore.householdProfiles.count > 1 {
            Label("\(dataStore.householdProfiles.count) people in this household", systemImage: "person.2.fill")
                .font(.subheadline)
                .foregroundStyle(Theme.cream.opacity(0.78))
        }
    }

    private var progressCard: some View {
        let progress = TodayProgress(
            completedCount: dataStore.todayCompletions.count,
            outstandingCount: dataStore.dueTasks.count
        )
        return HStack(spacing: 14) {
            ZStack {
                Circle().fill(Theme.hearthGold.opacity(0.18))
                Image(systemName: "flame.fill").foregroundStyle(Theme.hearthGold)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 3) {
                Text("Today’s progress").font(.headline)
                ProgressView(value: progress.fractionComplete)
                    .tint(Theme.hearthGold)
            }
            Spacer()
            Text("\(progress.completedCount) / \(progress.totalCount)")
                .font(.subheadline.weight(.bold))
        }
        .padding(14)
        .background(Theme.twilightSurface, in: RoundedRectangle(cornerRadius: 16))
    }

    /// The Mine/Everyone and room filters.
    private func applyingHomeFilters(_ tasks: [HouseholdTask]) -> [HouseholdTask] {
        var tasks = tasks
        if showOnlyMine && dataStore.hasMultipleAssignees {
            // "Mine" includes unassigned chores anyone can pick up.
            let me = dataStore.profile.id
            tasks = tasks.filter { $0.matches(.mine, currentProfileId: me) || $0.matches(.unassigned, currentProfileId: me) }
        }
        guard let selectedRoom else { return tasks }
        return tasks.filter { HouseholdTask.isSameRoom($0.room, selectedRoom) }
    }

    private func questFilterRow(rooms: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Today’s quests").font(.title3.weight(.bold))
                Spacer()
                if dataStore.hasMultipleAssignees {
                    Picker("Show", selection: $showOnlyMine) {
                        Text("Everyone").tag(false)
                        Text("Mine").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    // Home is always navy, so keep the system segmented control
                    // in its dark look even when the device is in light mode.
                    .environment(\.colorScheme, .dark)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    roomFilterChip("All", room: nil, icon: "square.grid.2x2.fill")
                    ForEach(rooms, id: \.self) { room in
                        roomFilterChip(room, room: room, icon: Theme.roomIcon(room))
                    }
                }
            }
        }
    }

    private func roomFilterChip(_ title: String, room: String?, icon: String) -> some View {
        FilterChip(label: title, icon: icon, isSelected: selectedRoom == room, style: .twilight) {
            withAnimation(.easeInOut(duration: 0.18)) { selectedRoom = room }
        }
    }

    @ViewBuilder
    private func homeQuestList(due: [HouseholdTask], anytime: [HouseholdTask]) -> some View {
        if dataStore.tasks.isEmpty {
            emptyTasksContent
                .twilightPanel()
        } else {
            if due.isEmpty {
                caughtUpContent
                    .twilightPanel()
            } else {
                let hiddenCount = showAllDue ? 0 : max(0, due.count - Self.collapsedDueCount)
                VStack(spacing: 9) {
                    ForEach(due.prefix(due.count - hiddenCount)) { task in
                        HomeQuestRow(task: task) { selectedTask = task }
                    }
                    if hiddenCount > 0 {
                        Button("Show \(hiddenCount) more") {
                            withAnimation { showAllDue = true }
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .buttonStyle(.plain)
                    }
                }
            }
            if !anytime.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Anytime").font(.headline)
                        .padding(.top, 4)
                    ForEach(anytime) { task in
                        HomeQuestRow(task: task) { selectedTask = task }
                    }
                }
            }
        }
    }

    private var addTaskButton: some View {
        HStack {
            Spacer()
            Button {
                if canCreateCustomTask { showAddTask = true } else { showProUpgrade = true }
            } label: {
                Label("Add task", systemImage: "plus")
                    .font(.headline)
                    .padding(.horizontal, 17)
                    .frame(minHeight: 48)
                    .foregroundStyle(Theme.adventureBlue)
                    .background(Theme.hearthGold, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dashboard-add-task")
        }
    }

    // MARK: - Tip Banner

    private var tipBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lightbulb.fill")
                .font(.title3)
                .foregroundStyle(Theme.hearthGold)

            Text(currentTip)
                .font(.caption)
                .foregroundStyle(Theme.cream.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .twilightPanel(padding: 12, cornerRadius: Theme.chipCornerRadius)
    }

    private var canCreateCustomTask: Bool {
        storeManager.canCreateCustomTask(existingCount: dataStore.customTaskCount)
    }

    // MARK: - Today's Tasks

    private var emptyTasksContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Start with a few recommended quests, or make one that fits your home exactly.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            NavigationLink {
                TaskListView(initialTab: .allTasks)
            } label: {
                Label("Choose starter quests", systemImage: "sparkles")
                    .adventurePrimaryAction()
            }
            .buttonStyle(.plain)

            Button {
                if canCreateCustomTask { showAddTask = true }
                else { showProUpgrade = true }
            } label: {
                Label("Create a custom task", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.onTwilightAccent)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
        }
    }

    private var caughtUpContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Nothing due right now", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.onTwilightSuccess)
            Text("Browse the catalog or check supplies while you wait for the next task.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            NavigationLink {
                TaskListView(initialTab: .allTasks)
            } label: {
                Text("Explore more quests")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.onTwilightAccent)
                    .frame(minHeight: 44, alignment: .leading)
            }
        }
    }

    // MARK: - Completed Tasks

    /// Tasks checked off today. Kept as its own clearly-labeled card, always
    /// visible even when empty, so it's obvious at a glance where a checked
    /// task lands — and, per issue #16, where to go undo an accidental tap.
    private var completedTasksSection: some View {
        let completions = dataStore.todayCompletions
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Completed Tasks", systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundStyle(Theme.onTwilightSuccess)
                Spacer()
                if !completions.isEmpty {
                    Text("\(completions.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if completions.isEmpty {
                Text("Nothing checked off yet today. Completed tasks land here so an accidental tap is easy to undo.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(completions) { completion in
                    CompletedTaskRow(completion: completion)
                }
            }
        }
        .twilightCard()
    }

    // MARK: - Seasonal Suggestions

    private var seasonalSuggestions: [SeasonalSuggestion] {
        let existingNames = Set(dataStore.tasks.map(\.name))
        return Season.current.suggestions.filter { !existingNames.contains($0.name) }
    }

    private var seasonalSection: some View {
        Group {
            if !seasonalSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("\(Season.current.rawValue) Tasks", systemImage: Season.current.icon)
                            .font(.headline)
                        Spacer()
                        Button {
                            withAnimation { showSeasonalSection = false }
                        } label: {
                            Text("Hide")
                                .font(.caption)
                                .foregroundStyle(Theme.onTwilightAccent)
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(seasonalSuggestions) { suggestion in
                        HStack(spacing: 10) {
                            Image(systemName: Theme.roomIcon(suggestion.suggestedRoom))
                                .foregroundStyle(Theme.roomColor(suggestion.suggestedRoom))
                                .frame(width: 24)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.name)
                                    .font(.subheadline.weight(.medium))
                                Text("\(suggestion.estimatedMinutes)m · \(suggestion.difficulty.label)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            Button {
                                Task { await dataStore.addCustomTask(suggestion.toTask()) }
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(Theme.onTwilightAccent)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Add \(suggestion.name)")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .twilightCard()
            }
        }
    }
}

// MARK: - Home Quest Row

/// The live counterpart to the rows demonstrated on onboarding page five.
/// It deliberately keeps the same room icon, navy card, and ellipsis menu so
/// the screen users land on behaves exactly like the screen they just learned.
private struct HomeQuestRow: View {
    @Environment(DataStore.self) private var dataStore
    let task: HouseholdTask
    let onSelect: () -> Void
    @State private var taskToDelete: HouseholdTask?

    private var assigneeName: String? {
        guard dataStore.hasMultipleAssignees else { return nil }
        return dataStore.member(id: task.defaultAssigneeId).map(dataStore.displayName(of:))
    }

    var body: some View {
        let color = Theme.roomColor(task.room)
        let status = dataStore.dueStatus(of: task)
        HStack(spacing: 12) {
            // Only the leading content opens the task, so taps on the
            // checkmark and menu never also navigate.
            HStack(spacing: 12) {
                Image(systemName: Theme.roomIcon(task.room))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 9))

                VStack(alignment: .leading, spacing: 2) {
                    Text(task.name).font(.subheadline.weight(.semibold))
                    HStack(spacing: 6) {
                        if status.isOverdue {
                            OverdueLabel(days: status.daysOverdue, color: Theme.coral)
                        }
                        Text(task.roomDisplayName)
                        Text("+\(task.xpReward) XP")
                        if let assigneeName {
                            Label(assigneeName, systemImage: "person.fill")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.cream.opacity(0.58))
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Opens task details")
            .accessibilityAction { onSelect() }

            CompleteTaskButton(task: task, tint: Theme.onTwilightSuccess, size: 36)
                .buttonStyle(.plain)
                .accessibilityLabel("Mark complete")

            Menu {
                Button("View details", systemImage: "info.circle", action: onSelect)
                Button("Delete task", systemImage: "trash", role: .destructive) {
                    taskToDelete = task
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.bold))
                    .frame(width: 36, height: 36)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Task options")
        }
        .padding(12)
        .background(Theme.adventureBlue.opacity(0.78), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Theme.cream.opacity(0.08))
        }
        .confirmDeleteTask($taskToDelete)
    }
}

// MARK: - Completed Task Row

struct CompletedTaskRow: View {
    @Environment(DataStore.self) private var dataStore
    let completion: TaskCompletion

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(completion.taskName)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text("+\(completion.totalXP) XP")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.hearthGold)
                    Text(completion.completedAt, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    CompletedByLabel(completion: completion)
                }
            }

            Spacer()

            // Tapping the checkmark undoes the completion — the "easily
            // uncheck an accidental tap" affordance from issue #16.
            if dataStore.canUndoCompletion(completion) {
                Button {
                    Task { await dataStore.uncompleteTask(completion) }
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.onTwilightSuccess)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Undo completion of \(completion.taskName)")
                .accessibilityIdentifier("undo-completion-\(completion.id)")
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.onTwilightSuccess)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Completed")
            }
        }
        .padding(.vertical, 4)
    }
}
