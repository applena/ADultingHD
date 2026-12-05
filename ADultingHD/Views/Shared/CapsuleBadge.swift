import SwiftUI

/// A short white label on a filled capsule: TODAY, DUE, YOU, Hero, ACTIVE.
struct CapsuleBadge: View {
    let text: String
    let color: Color
    let font: Font

    init(_ text: String, color: Color, font: Font = .caption2.bold()) {
        self.text = text
        self.color = color
        self.font = font
    }

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color, in: Capsule())
    }
}
