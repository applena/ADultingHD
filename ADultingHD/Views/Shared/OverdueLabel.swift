import SwiftUI

/// "3d overdue" beside a task, in the same wording on every screen.
struct OverdueLabel: View {
    let days: Int
    var color: Color = Theme.overdueRed

    var body: some View {
        Text("\(days)d overdue")
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
    }
}
