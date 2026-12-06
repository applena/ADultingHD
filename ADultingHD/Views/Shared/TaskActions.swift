import SwiftUI

/// The one way to complete a task from any screen. Holds its own in-flight
/// state so a double tap can't record two completions before the first one
/// finishes (`DataStore.completeTask` also drops near-duplicates).
struct CompleteTaskButton<Label: View>: View {
    @Environment(DataStore.self) private var dataStore
    let task: HouseholdTask
    var notes: String? = nil
    var onCompleted: () -> Void = {}
    @ViewBuilder let label: () -> Label
    @State private var isCompleting = false

    var body: some View {
        Button {
            guard !isCompleting else { return }
            isCompleting = true
            Task {
                await dataStore.completeTask(task, notes: notes)
                isCompleting = false
                onCompleted()
            }
        } label: {
            label()
        }
        .disabled(isCompleting)
    }
}

extension CompleteTaskButton where Label == CompleteTaskIcon {
    /// The standard round checkmark used on task rows.
    init(task: HouseholdTask, tint: Color = Theme.successGreen, size: CGFloat = 44) {
        self.init(task: task) { CompleteTaskIcon(tint: tint, size: size) }
    }
}

struct CompleteTaskIcon: View {
    let tint: Color
    let size: CGFloat

    var body: some View {
        Image(systemName: "checkmark.circle")
            .font(.title3)
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .contentShape(Rectangle())
    }
}

extension View {
    /// Asks before deleting `task`; every delete entry point goes through this.
    func confirmDeleteTask(_ task: Binding<HouseholdTask?>, onDeleted: @escaping () -> Void = {}) -> some View {
        modifier(ConfirmDeleteTask(task: task, onDeleted: onDeleted))
    }

    /// Pause/Resume and Delete as swipe actions and a context menu on a task row.
    func taskRowActions(_ task: HouseholdTask, onDelete: @escaping () -> Void) -> some View {
        modifier(TaskRowActions(task: task, onDelete: onDelete))
    }
}

private struct ConfirmDeleteTask: ViewModifier {
    @Environment(DataStore.self) private var dataStore
    @Binding var task: HouseholdTask?
    let onDeleted: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete Task?",
            isPresented: Binding(isPresent: $task),
            presenting: task
        ) { task in
            Button("Delete \(task.name)", role: .destructive) {
                Task {
                    await dataStore.deleteTask(task)
                    onDeleted()
                }
            }
        } message: { task in
            Text(dataStore.activeHousehold.isCloudBacked
                 ? "This deletes \"\(task.name)\" for everyone in this household. Past completions stay in history."
                 : "This deletes \"\(task.name)\". Past completions stay in history.")
        }
    }
}

/// Pause or resume a task; used by row swipe actions, context menus, and
/// the detail menu.
struct PauseTaskButton: View {
    @Environment(DataStore.self) private var dataStore
    let task: HouseholdTask

    var body: some View {
        Button { Task { await dataStore.toggleTask(task) } } label: {
            task.isActive
                ? Label("Pause", systemImage: "pause.circle")
                : Label("Resume", systemImage: "play.circle")
        }
    }
}

private struct TaskRowActions: ViewModifier {
    let task: HouseholdTask
    let onDelete: () -> Void

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .trailing) {
                // No destructive role: List would remove the row before the
                // confirmation dialog, and the real delete then crashes UIKit
                // with an invalid item count (TestFlight build 84).
                Button(action: onDelete) {
                    Label("Delete", systemImage: "trash")
                }
                .tint(.red)
                PauseTaskButton(task: task)
                    .tint(.gray)
            }
            .contextMenu {
                PauseTaskButton(task: task)
                Button(role: .destructive, action: onDelete) {
                    Label("Delete", systemImage: "trash")
                }
            }
    }
}

// MARK: - Reschedule without dragging

/// Quick "Move to…" choices. Shared by Schedule rows (context menu and
/// VoiceOver actions) and task detail, so dragging is never the only way.
enum RescheduleChoice: CaseIterable {
    case tomorrow, thisWeekend

    var title: String {
        switch self {
        case .tomorrow: "Tomorrow"
        case .thisWeekend: "This Weekend"
        }
    }

    /// The target day, or nil when it doesn't apply (it's already the weekend).
    func date(from now: Date = Date(), calendar: Calendar = .current) -> Date? {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .tomorrow:
            return calendar.date(byAdding: .day, value: 1, to: today)
        case .thisWeekend:
            guard !calendar.isDateInWeekend(today) else { return nil }
            return calendar.nextWeekend(startingAfter: today)?.start
        }
    }
}

struct RescheduleMenuItems: View {
    @Environment(DataStore.self) private var dataStore
    let task: HouseholdTask
    let onPickDate: () -> Void

    var body: some View {
        ForEach(RescheduleChoice.allCases, id: \.self) { choice in
            if choice.date() != nil {
                Button("Move to \(choice.title)") {
                    Task { await dataStore.rescheduleTask(task, to: choice) }
                }
            }
        }
        Button("Move to a Date…", action: onPickDate)
    }
}

extension DataStore {
    func rescheduleTask(_ task: HouseholdTask, to choice: RescheduleChoice) async {
        guard let date = choice.date() else { return }
        await rescheduleTask(task, to: date)
    }
}

struct RescheduleDateSheet: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(\.dismiss) private var dismiss
    let task: HouseholdTask
    @State private var date = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
    @State private var wasRefused = false

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Move \(task.name) to", selection: $date, in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date)
                    .datePickerStyle(.graphical)
                if wasRefused {
                    Text("This task couldn't be moved there. Pick today or a later day.")
                        .font(.caption)
                        .foregroundStyle(Theme.warningRed)
                }
            }
            .navigationTitle("Reschedule")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move") {
                        Task {
                            if await dataStore.rescheduleTask(task, to: date) {
                                dismiss()
                            } else {
                                wasRefused = true
                            }
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }
}
