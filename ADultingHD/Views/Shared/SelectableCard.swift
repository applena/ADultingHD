import SwiftUI

/// A selectable button that keeps its VoiceOver selection state in sync with its action.
struct SelectableCard<Content: View>: View {
    let isSelected: Bool
    let accessibilityIdentifier: String
    let accessibilityLabel: String
    let accessibilityHint: String
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    init(
        isSelected: Bool,
        accessibilityIdentifier: String,
        accessibilityLabel: String,
        accessibilityHint: String = "",
        action: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isSelected = isSelected
        self.accessibilityIdentifier = accessibilityIdentifier
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHint = accessibilityHint
        self.action = action
        self.content = content
    }

    var body: some View {
        Button(action: action) {
            content()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityIdentifier)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint(accessibilityHint)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
