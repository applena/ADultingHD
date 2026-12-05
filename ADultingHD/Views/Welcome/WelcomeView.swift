import SwiftUI

/// Hosts first-run setup.
struct WelcomeView: View {
    let onComplete: () -> Void

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ScreenBackground()
                WelcomeIntroductionView(
                    width: geometry.size.width,
                    height: geometry.size.height,
                    onComplete: onComplete
                )
            }
        }
    }
}

/// Shared pinned action treatment for the standard onboarding pages.
struct WelcomeActionBar: View {
    let title: String
    let action: () -> Void
    let isDisabled: Bool
    let showsProgress: Bool
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var secondaryIsDisabled = false

    var body: some View {
        VStack(spacing: 6) {
            Button(action: action) {
                Group {
                    if showsProgress {
                        ProgressView()
                            .tint(.white)
                            .accessibilityLabel("Working")
                    } else {
                        HStack(spacing: 8) {
                            Text(title)
                            Image(systemName: "arrow.right")
                                .accessibilityHidden(true)
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .adventurePrimaryAction()
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .opacity(isDisabled ? 0.58 : 1)
            .accessibilityIdentifier("onboarding-primary-action")
            .accessibilityLabel(title)

            if let secondaryTitle, let secondaryAction {
                Button(secondaryTitle, action: secondaryAction)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .buttonStyle(.plain)
                    .disabled(secondaryIsDisabled)
                    .accessibilityIdentifier("onboarding-secondary-action")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .background(.ultraThinMaterial)
    }
}
