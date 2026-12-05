import SwiftUI

/// A list section header with its item count on the trailing edge.
struct CountedSectionHeader<Title: View>: View {
    let count: Int
    @ViewBuilder var title: () -> Title

    var body: some View {
        HStack {
            title()
            Spacer()
            Text("\(count)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

extension CountedSectionHeader where Title == Text {
    init(_ title: LocalizedStringKey, count: Int) {
        self.init(count: count) { Text(title) }
    }
}

extension CountedSectionHeader where Title == RoomSectionLabel {
    /// A room's name, icon, and color.
    init(room: String, count: Int) {
        self.init(count: count) { RoomSectionLabel(room: room) }
    }
}

struct RoomSectionLabel: View {
    let room: String

    var body: some View {
        Label(room, systemImage: Theme.roomIcon(room))
            .foregroundStyle(Theme.roomColor(room))
    }
}
