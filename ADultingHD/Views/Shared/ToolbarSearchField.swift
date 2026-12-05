import SwiftUI

#if os(iOS)
/// The capsule search field iOS root screens put in the navigation bar.
struct ToolbarSearchField: View {
    let prompt: String
    @Binding var text: String
    var accessibilityLabel: String?
    var accessibilityIdentifier = ""

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .accessibilityLabel(accessibilityLabel ?? prompt)
                .accessibilityIdentifier(accessibilityIdentifier)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 280)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }
}
#endif
