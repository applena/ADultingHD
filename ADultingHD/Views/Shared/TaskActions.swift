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
            isPresented: Binding(get: { task != nil }, set: { if !$0 { task = nil } }),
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

private struct TaskRowActions: ViewModifier {
    @Environment(DataStore.self) private var dataStore
    let task: HouseholdTask
    let onDelete: () -> Void

    private var pauseLabel: some View {
        task.isActive
            ? Label("Pause", systemImage: "pause.circle")
            : Label("Resume", systemImage: "play.circle")
    }

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .trailing) {
                Button(role: .destructive, action: onDelete) {
                    Label("Delete", systemImage: "trash")
                }
                Button { Task { await dataStore.toggleTask(task) } } label: { pauseLabel }
                    .tint(.gray)
            }
            .contextMenu {
                Button { Task { await dataStore.toggleTask(task) } } label: { pauseLabel }
                Button(role: .destructive, action: onDelete) {
                    Label("Delete", systemImage: "trash")
                }
            }
    }
}
