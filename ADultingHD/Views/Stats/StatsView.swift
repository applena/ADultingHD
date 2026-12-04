import SwiftUI
import Charts

/// Aggregated stats pre-computed once per body evaluation. Previously each
/// chart re-ran `Dictionary(grouping: completions)` on render, so three charts
/// meant three full passes over every completion. Bundling the derived data
/// into one struct means each dependency is computed once.
private struct StatsAggregates {
    let completionsByDay: [Date: [TaskCompletion]]
    let taskRoomMap: [UUID: String]

    init(completions: [TaskCompletion], tasks: [HouseholdTask]) {
        let calendar = Calendar.current
        self.completionsByDay = Dictionary(grouping: completions) { calendar.startOfDay(for: $0.completedAt) }
        self.taskRoomMap = Dictionary(uniqueKeysWithValues:
            HouseholdTask.groupedByRoom(tasks, room: \.room).flatMap { room, tasks in
                tasks.map { ($0.id, room) }
            }
        )
    }
}

struct StatsView: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(StoreManager.self) private var storeManager
    @State private var showHousehold = false
    @ScaledMetric(relativeTo: .caption2) private var heatmapCell: CGFloat = 12

    /// Charts cover the active household only; in a shared household the
    /// user picks between their own work and everyone's.
    private var scopedCompletions: [TaskCompletion] {
        let completions = dataStore.activeHouseholdCompletions
        guard !(showHousehold && dataStore.hasMultipleAssignees) else { return completions }
        let me = dataStore.profile.id
        return completions.filter { $0.profileId == nil || $0.profileId == me }
    }

    @ViewBuilder
    private var scopePicker: some View {
        if dataStore.hasMultipleAssignees {
            Picker("Show stats for", selection: $showHousehold) {
                Text("Me").tag(false)
                Text("Household").tag(true)
            }
            .pickerStyle(.segmented)
        }
    }

    var body: some View {
        let aggregates = StatsAggregates(completions: scopedCompletions, tasks: dataStore.tasks)
        ZStack {
            ScreenBackground()
            ScrollView {
                #if os(macOS)
                macOSLayout(aggregates: aggregates)
                #else
                VStack(spacing: Theme.sectionSpacing) {
                    statsHeader
                    superstarSection
                    scopePicker
                    if storeManager.isPro {
                        xpPerDayChart(aggregates: aggregates)
                        completionTrendChart(aggregates: aggregates)
                        roomBreakdownChart(aggregates: aggregates)
                    } else {
                        ProPromptCard(title: "Pro Analytics", icon: "chart.bar.fill")
                    }
                    streakCalendar(aggregates: aggregates)
                }
                .padding()
                #endif
            }
            .rootTabScrollClearance()
        }
        .rootTabNavigation("Stats")
    }

    #if os(macOS)
    private func macOSLayout(aggregates: StatsAggregates) -> some View {
        VStack(spacing: Theme.sectionSpacing) {
            statsHeader
            superstarSection
            scopePicker
            if storeManager.isPro {
                HStack(alignment: .top, spacing: Theme.sectionSpacing) {
                    xpPerDayChart(aggregates: aggregates).frame(maxWidth: .infinity)
                    completionTrendChart(aggregates: aggregates).frame(maxWidth: .infinity)
                }
                HStack(alignment: .top, spacing: Theme.sectionSpacing) {
                    roomBreakdownChart(aggregates: aggregates).frame(maxWidth: .infinity)
                    streakCalendar(aggregates: aggregates).frame(maxWidth: .infinity)
                }
            } else {
                ProPromptCard(title: "Pro Analytics", icon: "chart.bar.fill")
                streakCalendar(aggregates: aggregates)
            }
        }
        .padding()
        .macOSContentFrame()
    }
    #endif

    private var statsHeader: some View {
        LandingHeader(
            eyebrow: "Analytics",
            title: "See what is actually getting done",
            subtitle: "\(dataStore.completions.count) completions tracked across \(dataStore.tasks.count) tasks. Use this to tune the routine instead of guessing.",
            icon: "chart.bar.xaxis",
            color: Theme.successGreen
        )
        .accessibilityIdentifier("stats-root-header")
    }

    // MARK: - Superstar of the Week

    /// Weekly XP leaderboard + "superstar" callout. Hidden entirely for
    /// solo households — see `DataStore.hasMultipleAssignees` — since there's
    /// no one to compete against.
    @ViewBuilder
    private var superstarSection: some View {
        if dataStore.hasMultipleAssignees {
            let entries = dataStore.weeklyLeaderboard
            let superstar = WeeklyLeaderboard.superstar(among: entries)
            VStack(alignment: .leading, spacing: 10) {
                NavigationLink {
                    HouseholdView()
                } label: {
                    Label("Household leaderboard", systemImage: "list.number")
                }

                Label("Superstar of the Week", systemImage: "crown.fill")
                    .font(.headline)
                    .foregroundStyle(Theme.xpGold)

                Text(superstarSubtitle(entries: entries, superstar: superstar))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    weeklyLeaderboardRow(entry: entry, rank: index + 1, isSuperstar: entry.id == superstar?.id)
                }
            }
            .card()
        }
    }

    private func superstarSubtitle(entries: [WeeklyXPEntry], superstar: WeeklyXPEntry?) -> String {
        if let superstar {
            return superstar.profile.id == dataStore.profile.id
                ? "You're leading the household this week!"
                : "\(superstar.profile.name) is leading the household this week!"
        }
        if entries.allSatisfy({ $0.weeklyXP == 0 }) {
            return "No XP earned yet this week — first to complete a task takes the crown."
        }
        return "It's a tie! Complete one more task to take the lead."
    }

    private func weeklyLeaderboardRow(entry: WeeklyXPEntry, rank: Int, isSuperstar: Bool) -> some View {
        HStack(spacing: 12) {
            Text("\(rank)")
                .font(.headline)
                .foregroundStyle(isSuperstar ? Theme.xpGold : .secondary)
                .frame(minWidth: 20)

            CompactAvatarView(
                avatarState: entry.profile.avatarState,
                size: 36,
                isCurrentUser: entry.profile.id == dataStore.profile.id
            )

            HStack(spacing: 4) {
                Text(entry.profile.name)
                    .font(.subheadline.weight(.medium))
                if entry.profile.id == dataStore.profile.id {
                    Text("YOU")
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Theme.levelPurple, in: Capsule())
                }
                if isSuperstar {
                    Image(systemName: "crown.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.xpGold)
                }
            }

            Spacer()

            Text("+\(entry.weeklyXP) XP")
                .font(.subheadline.bold())
                .foregroundStyle(Theme.xpGold)
        }
        .padding(.vertical, 4)
    }

    // MARK: - XP Per Day (last 14 days)

    private func xpPerDay(aggregates: StatsAggregates) -> [(date: Date, xp: Int)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let grouped = aggregates.completionsByDay
        return (0..<14).reversed().compactMap { offset -> (Date, Int)? in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let dayXP = (grouped[date] ?? []).reduce(0) { $0 + $1.xpEarned + $1.streakBonus }
            return (date, dayXP)
        }
    }

    private func xpPerDayChart(aggregates: StatsAggregates) -> some View {
        let xpPerDay = xpPerDay(aggregates: aggregates)
        return VStack(alignment: .leading, spacing: 8) {
            Label("XP Earned (Last 14 Days)", systemImage: "star.fill")
                .font(.headline)

            if xpPerDay.contains(where: { $0.xp > 0 }) {
                Chart(xpPerDay, id: \.date) { entry in
                    BarMark(
                        x: .value("Date", entry.date, unit: .day),
                        y: .value("XP", entry.xp)
                    )
                    .foregroundStyle(Theme.xpGold.gradient)
                    .cornerRadius(4)
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 2)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                    }
                }
                .frame(height: 200)
            } else {
                emptyState("Complete tasks to see your XP chart")
            }
        }
        .card()
    }

    // MARK: - Completion Trend (last 30 days)

    private func completionsPerDay(aggregates: StatsAggregates) -> [(date: Date, count: Int)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let grouped = aggregates.completionsByDay
        return (0..<30).reversed().compactMap { offset -> (Date, Int)? in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return (date, (grouped[date] ?? []).count)
        }
    }

    private func completionTrendChart(aggregates: StatsAggregates) -> some View {
        let completionsPerDay = completionsPerDay(aggregates: aggregates)
        return VStack(alignment: .leading, spacing: 8) {
            Label("Completions (Last 30 Days)", systemImage: "chart.line.uptrend.xyaxis")
                .font(.headline)

            if completionsPerDay.contains(where: { $0.count > 0 }) {
                Chart(completionsPerDay, id: \.date) { entry in
                    LineMark(
                        x: .value("Date", entry.date, unit: .day),
                        y: .value("Tasks", entry.count)
                    )
                    .foregroundStyle(Theme.successGreen)
                    .interpolationMethod(.catmullRom)

                    AreaMark(
                        x: .value("Date", entry.date, unit: .day),
                        y: .value("Tasks", entry.count)
                    )
                    .foregroundStyle(Theme.successGreen.opacity(0.1).gradient)
                    .interpolationMethod(.catmullRom)
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 7)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day(), centered: true)
                    }
                }
                .frame(height: 200)
            } else {
                emptyState("Complete tasks to see trends")
            }
        }
        .card()
    }

    // MARK: - Room Breakdown

    private func roomData(aggregates: StatsAggregates) -> [(room: String, count: Int)] {
        let roomMap = aggregates.taskRoomMap
        var counts: [String: Int] = [:]
        for completion in dataStore.completions {
            if let room = roomMap[completion.taskId] {
                counts[room, default: 0] += 1
            }
        }
        return counts.map { (room: $0.key, count: $0.value) }
            .sorted { $0.room.localizedCaseInsensitiveCompare($1.room) == .orderedAscending }
    }

    private func roomBreakdownChart(aggregates: StatsAggregates) -> some View {
        let roomData = roomData(aggregates: aggregates)
        return VStack(alignment: .leading, spacing: 8) {
            Label("Completions by Room", systemImage: "chart.pie")
                .font(.headline)

            if !roomData.isEmpty {
                Chart(roomData, id: \.room) { entry in
                    SectorMark(
                        angle: .value("Count", entry.count),
                        innerRadius: .ratio(0.5),
                        angularInset: 1.5
                    )
                    .foregroundStyle(Theme.roomColor(entry.room))
                    .cornerRadius(4)
                }
                .frame(height: 200)

                // Legend
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(roomData, id: \.room) { entry in
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Theme.roomColor(entry.room))
                                .frame(width: 8, height: 8)
                            Text(entry.room)
                                .font(.caption)
                            Spacer()
                            Text("\(entry.count)")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                emptyState("Complete tasks to see room breakdown")
            }
        }
        .card()
    }

    // MARK: - Streak Calendar (GitHub-style heatmap, last 12 weeks)

    private func streakData(aggregates: StatsAggregates) -> [Date: Int] {
        aggregates.completionsByDay.mapValues(\.count)
    }

    private func heatColor(count: Int) -> Color {
        switch count {
        case 0: return Color.secondary.opacity(0.1)
        case 1: return Theme.successGreen.opacity(0.3)
        case 2...3: return Theme.successGreen.opacity(0.5)
        case 4...6: return Theme.successGreen.opacity(0.7)
        default: return Theme.successGreen
        }
    }

    private func streakCalendar(aggregates: StatsAggregates) -> some View {
        let calendar = Calendar.current
        let data = streakData(aggregates: aggregates)
        let weeks = ActivityHeatmap.weeks(endingOn: Date(), calendar: calendar)
        let days = weeks.joined().compactMap { $0 }
        let total = days.reduce(0) { $0 + (data[$1] ?? 0) }
        let activeDays = days.filter { (data[$0] ?? 0) > 0 }.count
        return VStack(alignment: .leading, spacing: 8) {
            Label("Activity (Last 12 Weeks)", systemImage: "square.grid.3x3.fill")
                .font(.headline)

            HStack(spacing: 3) {
                VStack(spacing: 3) {
                    ForEach(Array(ActivityHeatmap.weekdayLabels(calendar: calendar).enumerated()), id: \.offset) { _, day in
                        Text(day)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: heatmapCell, height: heatmapCell)
                    }
                }

                ForEach(Array(weeks.enumerated()), id: \.offset) { _, week in
                    VStack(spacing: 3) {
                        ForEach(Array(week.enumerated()), id: \.offset) { _, date in
                            let count = date.map { data[$0] ?? 0 } ?? 0
                            RoundedRectangle(cornerRadius: 2)
                                .fill(date == nil ? Color.clear : heatColor(count: count))
                                .frame(width: heatmapCell, height: heatmapCell)
                                .help(date.map { "\(count) tasks on \($0.formatted(.dateTime.month().day()))" } ?? "")
                        }
                    }
                }
            }
            // One spoken summary instead of 84 unlabeled squares.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Activity over the last 12 weeks")
            .accessibilityValue("\(total) tasks on \(activeDays) days")

            HStack(spacing: 4) {
                Text("Less")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach([0, 1, 3, 5, 8], id: \.self) { count in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(heatColor(count: count))
                        .frame(width: heatmapCell, height: heatmapCell)
                }
                Text("More")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
        }
        .card()
    }

    // MARK: - Empty State

    private func emptyState(_ message: String) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 120)
    }
}

/// The 12-week activity grid: columns are weeks starting on the calendar's
/// first weekday, so the row labels are right on every day and in every locale.
enum ActivityHeatmap {
    /// Each week holds seven days in order; days after today are nil.
    static func weeks(endingOn now: Date, count: Int = 12, calendar: Calendar) -> [[Date?]] {
        let today = calendar.startOfDay(for: now)
        guard let thisWeek = calendar.dateInterval(of: .weekOfYear, for: today)?.start,
              let firstWeek = calendar.date(byAdding: .weekOfYear, value: -(count - 1), to: thisWeek) else { return [] }
        return (0..<count).map { week in
            (0..<7).map { day in
                guard let date = calendar.date(byAdding: .day, value: week * 7 + day, to: firstWeek),
                      date <= today else { return nil }
                return date
            }
        }
    }

    static func weekdayLabels(calendar: Calendar) -> [String] {
        let symbols = calendar.veryShortWeekdaySymbols
        let first = calendar.firstWeekday - 1
        return Array(symbols[first...] + symbols[..<first])
    }
}
