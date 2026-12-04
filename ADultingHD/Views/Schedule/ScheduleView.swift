import SwiftUI

struct ScheduleView: View {
    @Environment(DataStore.self) private var dataStore
    @State private var selectedDate = Date()
    @State private var showPowerHour = false
    @State private var expandedRooms: Set<String> = []
    @State private var groupsTodayByRoom = false
    /// The day card currently under a drag-to-reschedule hover, used to draw
    /// its drop-target highlight. `nil` when nothing is being dragged over
    /// any card. Shared by both `iOSLayout` and `macOSLayout` since they
    /// both render day cards through the same `weekDayCard`.
    @State private var dropTargetDate: Date?
    @State private var taskToReschedule: HouseholdTask?

    private var calendar: Calendar { Calendar.current }

    private var weekDates: [Date] {
        let start = calendar.startOfDay(for: selectedDate)
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    /// Bucket each active task by day across `dates`. Today gets
    /// carry-forward semantics (`isDue(on:)` — anything due or overdue as of
    /// today lands there, matching the app's main due list) so a missed
    /// task actually shows up as today's problem instead of vanishing.
    /// Future days show only each task's exact next occurrence — a forecast
    /// view isn't the place to repeat an already-overdue backlog item across
    /// every remaining day of the week.
    private func tasksByDate(for dates: [Date]) -> [Date: [HouseholdTask]] {
        var map: [Date: [HouseholdTask]] = Dictionary(uniqueKeysWithValues: dates.map { ($0, []) })
        let today = calendar.startOfDay(for: Date())
        for task in dataStore.activeTasks {
            guard let occurrence = task.nextOccurrence(calendar: calendar) else { continue }
            for date in dates {
                let isToday = calendar.isDate(date, inSameDayAs: today)
                let matches = isToday
                    ? Recurrence.isDue(occurrence: occurrence, on: date, calendar: calendar)
                    : calendar.isDate(occurrence, inSameDayAs: date)
                if matches { map[date, default: []].append(task) }
            }
        }
        return map
    }

    var body: some View {
        let today = calendar.startOfDay(for: Date())
        let dates = weekDates
        let allDates = dates.contains(today) ? dates : ([today] + dates)
        let tasksByDate = tasksByDate(for: allDates)
        let todayTasks = tasksByDate[today] ?? []
        let todayByRoom = HouseholdTask.groupedByRoom(todayTasks, room: \.room)
        let dueCount = dataStore.dueTasks.count

        return ZStack {
            ScreenBackground()
            ScrollView {
                #if os(macOS)
                macOSLayout(dates: dates, tasksByDate: tasksByDate, todayTasks: todayTasks, todayByRoom: todayByRoom, dueCount: dueCount)
                #else
                iOSLayout(dates: dates, tasksByDate: tasksByDate, todayTasks: todayTasks, todayByRoom: todayByRoom, dueCount: dueCount)
                #endif
            }
            .rootTabScrollClearance()
        }
        .rootTabNavigation("Schedule")
        .sheet(isPresented: $showPowerHour) {
            PowerHourView(tasks: todayTasks)
        }
        .sheet(item: $taskToReschedule) { task in
            RescheduleDateSheet(task: task)
        }
    }

    private var dueSummaryChip: some View {
        let overdueCount = dataStore.overdueTasks.count
        return HStack(spacing: 12) {
            Label("\(dataStore.dueTasks.count) due", systemImage: "clock.fill")
                .font(.subheadline)
                .foregroundStyle(Theme.streakOrange)
            if overdueCount > 0 {
                Label("\(overdueCount) overdue", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.overdueRed)
            }
        }
        .frame(maxWidth: .infinity)
        .card()
    }

    private func iOSLayout(
        dates: [Date],
        tasksByDate: [Date: [HouseholdTask]],
        todayTasks: [HouseholdTask],
        todayByRoom: [(String, [HouseholdTask])],
        dueCount: Int
    ) -> some View {
        VStack(spacing: Theme.sectionSpacing) {
            scheduleHeader(todayTasks: todayTasks, dueCount: dueCount)

            weekStrip

            if dueCount > 0 {
                dueSummaryChip
            }

            if !todayByRoom.isEmpty {
                todayBatchesCard(todayTasks: todayTasks, todayByRoom: todayByRoom)
            }

            ForEach(dates, id: \.self) { date in
                // Always render the card, even for an empty day — it's the
                // only drop target a drag-to-reschedule gesture has, and an
                // otherwise-free day is exactly where a user would want to
                // move a task to (issue #25).
                weekDayCard(date: date, tasks: tasksByDate[date] ?? [], todayListedAbove: !todayByRoom.isEmpty)
            }
        }
        .padding()
    }

    /// A one-line week picker: step a week at a time, jump to a date, or
    /// return to today, without a month calendar pushing the list down.
    private var weekStrip: some View {
        HStack(spacing: 4) {
            Button { shiftWeek(by: -1) } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Previous Week")

            DatePicker("Week starting", selection: $selectedDate, displayedComponents: .date)
                .datePickerStyle(.compact)
                .labelsHidden()

            Spacer(minLength: 0)

            if !calendar.isDateInToday(selectedDate) {
                Button("Today") { selectedDate = Date() }
                    .font(.subheadline.weight(.semibold))
            }

            Button { shiftWeek(by: 1) } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Next Week")
        }
        .card()
    }

    private func shiftWeek(by weeks: Int) {
        selectedDate = calendar.date(byAdding: .day, value: 7 * weeks, to: selectedDate) ?? selectedDate
    }

    #if os(macOS)
    private func macOSLayout(
        dates: [Date],
        tasksByDate: [Date: [HouseholdTask]],
        todayTasks: [HouseholdTask],
        todayByRoom: [(String, [HouseholdTask])],
        dueCount: Int
    ) -> some View {
        HStack(alignment: .top, spacing: Theme.sectionSpacing) {
            // Left: calendar picker (label hidden — it pushes the calendar off-center)
            DatePicker("", selection: $selectedDate, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .card()
                .frame(width: 260)

            // Right: summary + batches + week view
            VStack(spacing: Theme.sectionSpacing) {
                scheduleHeader(todayTasks: todayTasks, dueCount: dueCount)

                if dueCount > 0 {
                    dueSummaryChip
                }

                if !todayByRoom.isEmpty {
                    todayBatchesCard(todayTasks: todayTasks, todayByRoom: todayByRoom)
                }

                ForEach(dates, id: \.self) { date in
                    // Always render the card — see the iOS layout's comment
                    // above; the same reasoning applies to both layouts.
                    weekDayCard(date: date, tasks: tasksByDate[date] ?? [], todayListedAbove: !todayByRoom.isEmpty)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
        .padding(.top, 8)
    }
    #endif

    private func scheduleHeader(
        todayTasks: [HouseholdTask],
        dueCount: Int
    ) -> some View {
        LandingHeader(
            eyebrow: "Schedule",
            title: dueCount == 0 ? "Nothing is pressing today" : "Plan today's cleaning run",
            subtitle: todayTasks.isEmpty
                ? "Pick a date to see upcoming maintenance and recurring work."
                : "\(todayTasks.count) scheduled tasks, about \(todayTasks.totalMinutes) minutes total.",
            icon: "calendar.badge.clock",
            color: dueCount == 0 ? Theme.successGreen : Theme.streakOrange
        )
        .accessibilityIdentifier("schedule-root-header")
    }

    private func todayBatchesCard(
        todayTasks: [HouseholdTask],
        todayByRoom: [(String, [HouseholdTask])]
    ) -> some View {
        let completedCount = dataStore.todayCompletions.count
        let totalCount = todayTasks.count + completedCount
        let progress = totalCount == 0 ? 0.0 : min(Double(completedCount) / Double(totalCount), 1.0)

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.15), lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(Theme.successGreen, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 36, height: 36)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Today's Tasks")
                        .font(.headline)
                    Text("\(todayTasks.count) scheduled tasks — about \(todayTasks.totalMinutes / 60)h \(todayTasks.totalMinutes % 60)m")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            if todayTasks.count >= 2 {
                Button {
                    showPowerHour = true
                } label: {
                    Label("Start Power Hour", systemImage: "bolt.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Theme.xpFill, in: RoundedRectangle(cornerRadius: Theme.chipCornerRadius))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }

            Picker("Today's layout", selection: $groupsTodayByRoom) {
                Text("Tasks").tag(false)
                Text("Rooms").tag(true)
            }
            .pickerStyle(.segmented)

            if groupsTodayByRoom {
                ForEach(todayByRoom, id: \.0) { room, tasks in
                    batchSection(room: room, tasks: tasks)
                }
            } else {
                VStack(spacing: 4) {
                    ForEach(todayTasks) { task in
                        todayTaskRow(task)
                    }
                }
            }
        }
        .card()
    }

    private func batchSection(room: String, tasks: [HouseholdTask]) -> some View {
        let isExpanded = expandedRooms.contains(room)
        let category = TaskCategory.legacyFallback(for: room)
        let catColor = Theme.roomColor(room)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isExpanded {
                        expandedRooms.remove(room)
                    } else {
                        expandedRooms.insert(room)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)

                    Image(systemName: category.icon)
                        .foregroundStyle(catColor)

                    Text(room)
                        .font(.subheadline.weight(.medium))

                    Spacer()

                    Text("\(tasks.count)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Text("\(tasks.totalMinutes)m")
                        .font(.caption)
                        .foregroundStyle(.tertiary)

                    Text("+\(tasks.totalXP) XP")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.xpGold)
                }
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Expanded task list
            if isExpanded {
                VStack(spacing: 2) {
                    ForEach(tasks) { task in
                        todayTaskRow(task)
                            .padding(.leading, 22)
                    }
                }
                .padding(.bottom, 4)
            }
        }
        .padding(.leading, 4)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(catColor.opacity(0.6))
                .frame(width: 3)
        }
    }

    private func todayTaskRow(_ task: HouseholdTask) -> some View {
        HStack(spacing: 10) {
            CompleteTaskButton(task: task) {
                Image(systemName: "circle")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Complete \(task.name)")

            Text(task.name)
                .font(.subheadline)

            Spacer()

            if let room = task.room {
                Text(room)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text("\(task.estimatedMinutes)m")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
        .contextMenu {
            if task.frequency != .daily {
                RescheduleMenuItems(task: task) { taskToReschedule = task }
            }
        }
    }

    @ViewBuilder
    private func weekDayCard(date: Date, tasks: [HouseholdTask], todayListedAbove: Bool) -> some View {
        // Today's tasks are already listed in the Today card; its day card
        // stays (as a drop target) but doesn't list them a second time.
        let listsTasks = !(todayListedAbove && calendar.isDateInToday(date))
        // Past days are not drop targets: a move there would be refused.
        if date < calendar.startOfDay(for: Date()) {
            weekDayCardContent(date: date, tasks: tasks, acceptsDrops: false, listsTasks: listsTasks)
        } else {
            weekDayCardContent(date: date, tasks: tasks, acceptsDrops: true, listsTasks: listsTasks)
                .dropDestination(for: String.self) { items, _ in
                    guard let idString = items.first,
                          let taskId = UUID(uuidString: idString),
                          let task = dataStore.tasks.first(where: { $0.id == taskId }) else { return false }
                    Task { await dataStore.rescheduleTask(task, to: date) }
                    return true
                } isTargeted: { isTargeted in
                    dropTargetDate = isTargeted ? date : nil
                }
        }
    }

    private func weekDayCardContent(date: Date, tasks: [HouseholdTask], acceptsDrops: Bool, listsTasks: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(date, format: .dateTime.weekday(.wide).month().day())
                    .font(.headline)
                if calendar.isDateInToday(date) {
                    Text("TODAY")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.accentFill, in: Capsule())
                }
                Spacer()
                Text("\(tasks.count) tasks")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if tasks.isEmpty {
                Text(acceptsDrops ? "Nothing scheduled — drop a task here to move it" : "Nothing scheduled")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else if !listsTasks {
                Text("Listed in Today's Tasks above")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            ForEach(listsTasks ? tasks : []) { task in
                let status = task.dueStatus()
                // Daily tasks are "due" every day by design, so dragging one
                // to another day wouldn't have a distinct effect — only
                // weekly/monthly-ish tasks with a specific scheduled day are
                // worth the drag-to-reschedule affordance (issue #25).
                let isReschedulable = task.frequency != .daily
                let row = HStack(spacing: 8) {
                    Image(systemName: task.category.icon)
                        .foregroundStyle(Theme.roomColor(task.room))
                        .frame(width: 20)
                    Text(task.name)
                        .font(.subheadline)
                    Spacer()
                    if status.isOverdue {
                        Text("\(status.daysOverdue)d overdue")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.overdueRed)
                    } else {
                        Text("\(task.estimatedMinutes)m")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if isReschedulable {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                if isReschedulable {
                    row.draggable(task.id.uuidString)
                        .contextMenu {
                            RescheduleMenuItems(task: task) { taskToReschedule = task }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAction(named: "Move to Tomorrow") {
                            if let date = RescheduleChoice.tomorrow.date() {
                                Task { await dataStore.rescheduleTask(task, to: date) }
                            }
                        }
                        .accessibilityAction(named: "Move to a Date") { taskToReschedule = task }
                } else {
                    row
                }
            }

            if listsTasks && !tasks.isEmpty {
                let totalMinutes = tasks.totalMinutes
                let totalXP = tasks.totalXP
                HStack {
                    Text("Total: \(totalMinutes) min")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("+\(totalXP) XP")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.xpGold)
                }
            }
        }
        .padding(Theme.cardPadding)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
        .overlay {
            if let dropTargetDate, calendar.isDate(dropTargetDate, inSameDayAs: date) {
                RoundedRectangle(cornerRadius: Theme.cornerRadius)
                    .strokeBorder(Theme.accent, lineWidth: 2)
            }
        }
    }
}

// MARK: - Power Hour

struct PowerHourView: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(\.dismiss) private var dismiss
    /// Snapshot of the tasks due when the session opened. The live due list
    /// shrinks as tasks are completed, so the session never indexes into it.
    @State private var session: PowerHourSession
    @State private var startingXP: Int?
    @State private var isCompleting = false

    init(tasks: [HouseholdTask]) {
        _session = State(initialValue: PowerHourSession(taskIDs: tasks.map(\.id), startedAt: Date()))
    }

    /// The current task's live value, or `nil` once the session is over.
    private var currentTask: HouseholdTask? {
        guard let id = session.currentID else { return nil }
        return dataStore.tasks.first { $0.id == id }
    }

    private var xpEarned: Int {
        max(0, dataStore.profile.totalXP - (startingXP ?? dataStore.profile.totalXP))
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 24) {
                        if session.isFinished {
                            summary
                        } else if let task = currentTask {
                            progressHeader
                            taskCard(task)
                        }
                    }
                    .padding()
                    .frame(minHeight: geo.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .navigationTitle("Power Hour")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if session.isFinished {
                        Button("Done") { dismiss() }
                    } else {
                        Button("End") { session.end(at: Date()) }
                    }
                }
            }
            .onAppear {
                if startingXP == nil { startingXP = dataStore.profile.totalXP }
            }
            .onChange(of: session.currentID, initial: true) { _, id in
                // A task deleted mid-session can't be shown; move past it.
                if let id, !dataStore.tasks.contains(where: { $0.id == id }) {
                    session.skip(id, at: Date())
                }
            }
        }
        // The sheet covers the root overlay; celebrate here too.
        .celebrationOverlay()
    }

    private var progressHeader: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Task \(session.position) of \(session.taskIDs.count)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                elapsedLabel
            }
            ProgressView(value: Double(session.handledCount), total: Double(max(session.taskIDs.count, 1)))
                .tint(Theme.successGreen)
        }
    }

    /// Elapsed time from the session's start date, so it stays correct
    /// while the device is locked or the app is in the background.
    private var elapsedLabel: some View {
        TimelineView(.periodic(from: session.startedAt, by: 1)) { context in
            Text(Self.formatTime(session.elapsedSeconds(at: context.date)))
                .font(.system(.title3, design: .monospaced).bold())
                .foregroundStyle(Theme.streakOrange)
        }
    }

    @ViewBuilder
    private func taskCard(_ task: HouseholdTask) -> some View {
        Image(systemName: task.category.icon)
            .font(.system(size: 50))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .foregroundStyle(Theme.roomColor(task.room))
            .accessibilityHidden(true)

        Text(task.name)
            .font(.title.bold())
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

        if !task.description.isEmpty {
            Text(task.description)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }

        Text("~\(task.estimatedMinutes) min")
            .font(.subheadline)
            .foregroundStyle(.secondary)

        if !task.checklist.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("Steps", systemImage: "checklist")
                    .font(.headline)
                ForEach(Array(task.checklist.enumerated()), id: \.element.id) { index, step in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(index + 1). \(step.text)")
                            .font(.subheadline)
                        if !step.instructions.isEmpty {
                            Text(step.instructions)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !task.supplies.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("Supplies", systemImage: "basket")
                    .font(.headline)
                Text(task.supplies.joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        Button {
            complete(task)
        } label: {
            Label(session.position < session.taskIDs.count ? "Done — Next" : "Done — Finish!", systemImage: "checkmark.circle.fill")
        }
        .buttonStyle(.successAction)
        .disabled(isCompleting)

        Button("Skip") { session.skip(task.id, at: Date()) }
            .foregroundStyle(.secondary)
            .disabled(isCompleting)
    }

    private var summary: some View {
        VStack(spacing: 16) {
            Image(systemName: "trophy.fill")
                .font(.system(size: 60))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .foregroundStyle(Theme.xpGold)
                .accessibilityHidden(true)
            Text(session.handledCount == session.taskIDs.count ? "All done!" : "Session ended")
                .font(.title.bold())
            VStack(spacing: 6) {
                Text("\(session.completedIDs.count) of \(session.taskIDs.count) tasks done")
                Text("+\(xpEarned) XP")
                    .foregroundStyle(Theme.xpGold)
                Text("Time: \(Self.formatTime(session.elapsedSeconds(at: Date())))")
            }
            .font(.headline)
            Button("Done") { dismiss() }
                .buttonStyle(.successAction)
        }
    }

    private func complete(_ task: HouseholdTask) {
        guard !isCompleting else { return }
        isCompleting = true
        Task {
            await dataStore.completeTask(task)
            session.complete(task.id, at: Date())
            isCompleting = false
        }
    }

    private static func formatTime(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
