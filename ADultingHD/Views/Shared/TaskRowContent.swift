import SwiftUI

/// The room icon and task name used in compact lists, with screen-specific trailing content.
struct CompactTaskRow<Accessory: View>: View {
    let task: HouseholdTask
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: Theme.roomIcon(task.room))
                .foregroundStyle(Theme.roomColor(task.room))
                .frame(width: 20)
            Text(task.name)
                .font(.subheadline)
            Spacer()
            accessory()
        }
    }
}

/// Leaves the labels as siblings so the caller controls their spacing and layout.
struct TaskRoomAndDuration: View {
    let task: HouseholdTask

    var body: some View {
        if let room = task.room {
            Text(room)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Text("\(task.estimatedMinutes)m")
            .font(.caption)
            .foregroundStyle(.tertiary)
    }
}
