import WidgetKit
import SwiftUI

// MARK: - Timeline Entry

struct TaskEntry: TimelineEntry {
    let date: Date
    let dueTasks: Int
    let streak: Int
    let level: Int
    let levelTitle: String
    let xpProgress: Double
    let totalXP: Int
    let todayCompleted: Int
    let nextTask: String?
}

// MARK: - Timeline Provider

struct TaskTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> TaskEntry {
        TaskEntry(date: Date(), dueTasks: 5, streak: 7, level: 3, levelTitle: "Chore Champion", xpProgress: 0.6, totalXP: 450, todayCompleted: 2, nextTask: "Wash Dishes")
    }

    func getSnapshot(in context: Context, completion: @escaping (TaskEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TaskEntry>) -> Void) {
        let entry = currentEntry()
        let nextUpdate = Calendar.current.date(byAdding: .minute, value: 30, to: Date()) ?? Date()
        completion(Timeline(entries: [entry], policy: .after(nextUpdate)))
    }

    private func currentEntry() -> TaskEntry {
        TaskEntry(
            date: Date(),
            dueTasks: SharedDefaults.dueTasks,
            streak: SharedDefaults.streak,
            level: SharedDefaults.level,
            levelTitle: SharedDefaults.levelTitle,
            xpProgress: SharedDefaults.xpProgress,
            totalXP: SharedDefaults.totalXP,
            todayCompleted: SharedDefaults.todayCompleted,
            nextTask: SharedDefaults.nextTask
        )
    }
}

// MARK: - Small Widget

struct SmallWidgetView: View {
    let entry: TaskEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "flame.fill")
                    .foregroundStyle(entry.streak > 0 ? .orange : .gray)
                Text("\(entry.streak)d")
                    .font(.caption.bold())
                Spacer()
                Text("Lv \(entry.level)")
                    .font(.caption.bold())
                    .foregroundStyle(.purple)
            }

            Spacer(minLength: 0)

            if entry.dueTasks > 0 {
                Text("\(entry.dueTasks)")
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                Text(entry.dueTasks == 1 ? "chore due" : "chores due")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "checkmark.seal.fill")
                    .font(.title)
                    .foregroundStyle(.green)
                Text("All caught up")
                    .font(.caption.bold())
            }

            if entry.todayCompleted > 0 {
                Text("\(entry.todayCompleted) done today")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

// MARK: - Medium Widget

struct MediumWidgetView: View {
    let entry: TaskEntry

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: "flame.fill")
                        .foregroundStyle(entry.streak > 0 ? .orange : .gray)
                    Text("\(entry.streak)d streak")
                        .font(.caption.bold())
                }

                Text(entry.dueTasks > 0 ? "\(entry.dueTasks) due" : "All caught up")
                    .font(.title.bold())
                    .minimumScaleFactor(0.7)

                if entry.todayCompleted > 0 {
                    Text("\(entry.todayCompleted) done today")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let next = entry.nextTask {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.right.circle.fill")
                            .font(.caption)
                        Text(next)
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                }
            }

            Spacer()

            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .stroke(Color.purple.opacity(0.2), lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: entry.xpProgress)
                        .stroke(Color.purple, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(entry.level)")
                        .font(.title2.bold())
                        .foregroundStyle(.purple)
                }
                .frame(width: 50, height: 50)

                Text(entry.levelTitle)
                    .font(.caption2.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("\(entry.totalXP) XP")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

// MARK: - Widget Configuration

struct ADultingHDWidget: Widget {
    let kind = "ADultingHDWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: TaskTimelineProvider()) { entry in
            WidgetEntryView(entry: entry)
        }
        .configurationDisplayName("ADultingHD")
        .description("Chores due in your current household, your streak, and your level.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct WidgetEntryView: View {
    @Environment(\.widgetFamily) var family
    let entry: TaskEntry

    var body: some View {
        switch family {
        case .systemMedium:
            MediumWidgetView(entry: entry)
        default:
            SmallWidgetView(entry: entry)
        }
    }
}

@main
struct ADultingHDWidgetBundle: WidgetBundle {
    var body: some Widget {
        ADultingHDWidget()
    }
}
