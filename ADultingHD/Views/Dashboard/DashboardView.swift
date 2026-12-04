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
        GameTip(text: "When completing a task, expand the description to see exactly what's involved."),
        GameTip(text: "Add notes when you complete a task to track what you did."),
        GameTip(text: "Tap the frequency on any task to change how often it's due."),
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
        questFilterRow(rooms: HouseholdTask.distinctRooms((due + anytime).map(\.room)))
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

    private var todayTaskTotal: Int {
        dataStore.dueTasks.count + dataStore.todayCompletions.count
    }

    private var progressCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(Theme.hearthGold.opacity(0.18))
                Image(systemName: "flame.fill").foregroundStyle(Theme.hearthGold)
            }
            .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 3) {
                Text("Today’s progress").font(.headline)
                ProgressView(value: Double(dataStore.todayCompletions.count), total: Double(max(todayTaskTotal, 1)))
                    .tint(Theme.hearthGold)
            }
            Spacer()
            Text("\(dataStore.todayCompletions.count) / \(todayTaskTotal)")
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
        return tasks.filter { HouseholdTask.roomIdentity($0.room) == HouseholdTask.roomIdentity(selectedRoom) }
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
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    roomFilterChip("All", room: nil, icon: "square.grid.2x2.fill")
                    ForEach(rooms, id: \.self) { room in
                        roomFilterChip(room, room: room, icon: TaskCategory.legacyFallback(for: room).icon)
                    }
                }
            }
        }
    }

    private func roomFilterChip(_ title: String, room: String?, icon: String) -> some View {
        let selected = selectedRoom == room
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) { selectedRoom = room }
        } label: {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .foregroundStyle(selected ? Theme.adventureBlue : Theme.cream.opacity(0.86))
                .background(selected ? Theme.cream : Theme.twilightSurface, in: Capsule())
        }
        .buttonStyle(.plain)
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
        }
    }

    // MARK: - Hero Section

    /// Just the greeting header — the avatar/level/XP recap that used to
    /// live here was redundant with `statsRow` and the Profile tab, and
    /// made the dashboard feel busy (issue #16). Total XP and level detail
    /// still live in Profile.
    private var heroSection: some View {
        let hasDueTasks = !dataStore.dueTasks.isEmpty
        let hasOverdueTasks = !dataStore.overdueTasks.isEmpty
        return LandingHeader(
            eyebrow: nil,
            title: greeting,
            subtitle: subtitle,
            icon: hasDueTasks ? "clock.badge.exclamationmark.fill" : "checkmark.seal.fill",
            color: !hasDueTasks
                ? Theme.onTwilightSuccess
                : (hasOverdueTasks ? Theme.coral : Theme.hearthGold)
        )
        .accessibilityIdentifier("home-root-header")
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

    // MARK: - Stats Row

    private var statsRow: some View {
        HStack(spacing: 12) {
            StatCard(
                title: "Streak",
                value: "\(dataStore.profile.currentStreak)d",
                icon: "flame.fill",
                color: dataStore.profile.currentStreak > 0 ? Theme.hearthGold : .secondary
            )
            StatCard(
                title: "XP Today",
                value: "+\(dataStore.todayXP)",
                icon: "star.fill",
                color: Theme.hearthGold
            )
        }
    }

    @ViewBuilder
    private var roomSummaryRow: some View {
        let rooms = HouseholdTask.distinctRooms(dataStore.activeTasks.map(\.room))

        if !rooms.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Rooms in your rotation")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    NavigationLink("See all", destination: TaskListView())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.onTwilightAccent)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(rooms, id: \.self) { room in
                            let category = TaskCategory.legacyFallback(for: room)
                            let dueCount = dataStore.dueTasks.filter {
                                HouseholdTask.roomIdentity($0.room) == HouseholdTask.roomIdentity(room)
                            }.count
                            NavigationLink {
                                TaskListView(initialRoom: room)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: category.icon)
                                        .font(.caption.weight(.semibold))
                                    Text(room)
                                        .font(.caption.weight(.semibold))
                                    if dueCount > 0 {
                                        Text("\(dueCount)")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .background(Theme.coral.opacity(0.18), in: Capsule())
                                    }
                                }
                                .foregroundStyle(Theme.roomColor(room))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 9)
                                .background(.background, in: Capsule())
                                .overlay {
                                    Capsule().strokeBorder(Theme.roomColor(room).opacity(0.24))
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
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
        return currentSeasonSuggestions().filter { !existingNames.contains($0.name) }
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
                            Image(systemName: suggestion.category.icon)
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
        let status = task.dueStatus()
        HStack(spacing: 12) {
            // Only the leading content opens the task, so taps on the
            // checkmark and menu never also navigate.
            HStack(spacing: 12) {
                Image(systemName: task.category.icon)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 9))

                VStack(alignment: .leading, spacing: 2) {
                    Text(task.name).font(.subheadline.weight(.semibold))
                    HStack(spacing: 6) {
                        if status.isOverdue {
                            Text("\(status.daysOverdue)d overdue")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.coral)
                        }
                        Text(task.room ?? "Whole home")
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

// MARK: - Complete Task Sheet

struct CompleteTaskSheet: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(\.dismiss) private var dismiss
    let task: HouseholdTask
    @State private var showDescription = false
    @State private var notes = ""
    @State private var checkedStepIds: Set<UUID> = []
    @State private var expandedStepId: UUID?

    var body: some View {
        // Already done this cycle: completing again earns only a little.
        let isRepeat = RewardEngine.timing(of: task, at: Date(), calendar: .current) == .repeated
        return NavigationStack {
            Form {
                Section {
                    HStack {
                        Image(systemName: task.category.icon)
                            .foregroundStyle(Theme.roomColor(task.room))
                        Text(task.name)
                            .font(.headline)
                        Spacer()
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill")
                                .font(.caption)
                            Text("+\(isRepeat ? RewardEngine.repeatCompletionXP : task.xpReward) XP")
                                .font(.subheadline.bold())
                        }
                        .foregroundStyle(Theme.hearthGold)
                    }
                    if isRepeat {
                        Text("Already done this cycle, so this counts for \(RewardEngine.repeatCompletionXP) XP. Full XP returns when it's due again.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !task.description.isEmpty {
                        Button {
                            withAnimation { showDescription.toggle() }
                        } label: {
                            HStack {
                                Text("What's involved")
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: showDescription ? "chevron.up" : "chevron.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        if showDescription {
                            Text(task.description)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !task.checklist.isEmpty {
                    Section {
                        ForEach(task.checklist) { step in
                            checklistRow(step)
                        }
                    } header: {
                        HStack {
                            Text("Checklist")
                            Spacer()
                            Text("\(checkedStepIds.count)/\(task.checklist.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !task.supplies.isEmpty {
                    Section("Supplies needed") {
                        ForEach(task.supplies, id: \.self) { supply in
                            Label(supply, systemImage: "circle.fill")
                                .font(.subheadline)
                                .labelStyle(SupplyLabelStyle())
                        }
                    }
                }

                Section("Notes (optional)") {
                    TextField("How did it go?", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .navigationTitle("Complete Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    CompleteTaskButton(task: task, notes: notes.isEmpty ? nil : notes, onCompleted: { dismiss() }) {
                        Text("Done")
                    }
                }
            }
        }
    }

    private func checklistRow(_ step: ChecklistItem) -> some View {
        let checked = checkedStepIds.contains(step.id)
        let expanded = expandedStepId == step.id
        let hasInstructions = !step.instructions.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    toggleChecked(step.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(checked ? Theme.onTwilightSuccess : .secondary)
                        Text(step.text)
                            .font(.subheadline)
                            .strikethrough(checked, color: .secondary)
                            .foregroundStyle(checked ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(step.text)
                .accessibilityValue(checked ? "Checked" : "Not checked")
                .accessibilityHint("Double tap to \(checked ? "uncheck" : "check") this step")
                .accessibilityIdentifier("checklist-step-\(step.id)")

                if hasInstructions {
                    Button {
                        expandedStepId = expanded ? nil : step.id
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "info.circle")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(expanded ? "Hide" : "Show") instructions for \(step.text)")
                    .accessibilityIdentifier("checklist-instructions-\(step.id)")
                }
            }
            if expanded && hasInstructions {
                Text(step.instructions)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 32)
            }
        }
    }

    private func toggleChecked(_ id: UUID) {
        if checkedStepIds.contains(id) { checkedStepIds.remove(id) }
        else { checkedStepIds.insert(id) }
    }
}

struct SupplyLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .font(.system(size: 5))
                .foregroundStyle(.secondary)
            configuration.title
        }
    }
}

// MARK: - Stat Card

struct StatCard: View {
    let title: String
    let value: String
    let icon: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon)
                    .font(.headline)
                    .foregroundStyle(color)
                    .frame(width: 28, height: 28)
                    .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.chipCornerRadius))
                Spacer()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.system(.title3, design: .rounded).weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .card()
    }
}
