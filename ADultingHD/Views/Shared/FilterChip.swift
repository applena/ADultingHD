import SwiftUI

/// A 44pt capsule toggle for filtering lists by room or category.
struct FilterChip: View {
    enum Style {
        /// Accent fill on a system background.
        case standard
        /// Cream on Home's twilight panels.
        case twilight

        var font: Font { self == .twilight ? .caption.weight(.semibold) : .caption }
        var horizontalPadding: CGFloat { self == .twilight ? 11 : 10 }
    }

    let label: String
    var icon: String?
    let isSelected: Bool
    var style = Style.standard
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.caption) }
                Text(label).font(style.font)
            }
            .padding(.horizontal, style.horizontalPadding)
            .frame(minHeight: 44)
            .foregroundStyle(foreground)
            .background(background, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var foreground: Color {
        switch style {
        case .standard: isSelected ? .white : .primary
        case .twilight: isSelected ? Theme.adventureBlue : Theme.cream.opacity(0.86)
        }
    }

    private var background: Color {
        switch style {
        case .standard: isSelected ? Theme.accentFill : Color.secondary.opacity(0.12)
        case .twilight: isSelected ? Theme.cream : Theme.twilightSurface
        }
    }
}
