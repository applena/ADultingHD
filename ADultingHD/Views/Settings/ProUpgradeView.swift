import SwiftUI

struct ProUpgradeView: View {
    @Environment(StoreManager.self) private var storeManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    header
                    featureList
                    purchaseSection
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .task {
            if storeManager.proProduct == nil, !storeManager.isLoadingProducts {
                await storeManager.loadProducts()
            }
        }
        .onChange(of: storeManager.purchaseState) { _, state in
            // Confirm briefly, then close: the paywall has nothing left to sell.
            guard state == .purchased || state == .restored else { return }
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                dismiss()
            }
        }
        .onDisappear { storeManager.clearPurchaseOutcome() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: "crown.fill")
                .font(.system(size: 50))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .foregroundStyle(Theme.xpGold)

            Text("Upgrade to Pro")
                .font(.system(.title, design: .rounded).weight(.bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text("One-time purchase. No subscription. Ever.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 20)
        .padding(.horizontal, 24)
    }

    // MARK: - Feature List

    private var featureList: some View {
        VStack(spacing: 0) {
            ForEach(Array(ProFeature.allCases.enumerated()), id: \.element) { index, feature in
                HStack(spacing: 14) {
                    Image(systemName: feature.icon)
                        .font(.title3)
                        .foregroundStyle(Theme.levelPurple)
                        .frame(minWidth: 30)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(feature.title)
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(feature.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer()
                }
                .padding(.vertical, 10)
                .padding(.horizontal)

                if index < ProFeature.allCases.count - 1 {
                    Divider().padding(.leading, 56)
                }
            }
        }
        .cardBackground()
        .padding(.horizontal)
    }

    // MARK: - Purchase

    private var purchaseSection: some View {
        VStack(spacing: 12) {
            if storeManager.isPro {
                Label("You're Pro. Thank you!", systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundStyle(Theme.successGreen)
            } else if storeManager.productsUnavailable {
                VStack(spacing: 8) {
                    Text("Couldn't reach the App Store.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Retry") { Task { await storeManager.loadProducts() } }
                        .buttonStyle(.bordered)
                }
            } else {
                buyButton
            }

            if !storeManager.isPro {
                Button {
                    Task { await storeManager.restorePurchases() }
                } label: {
                    Text("Restore Purchase")
                        .font(.subheadline)
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(storeManager.isPurchasing)
            }

            if let message = storeManager.purchaseState.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(storeManager.purchaseState.isError ? Theme.warningRed : .secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pro-purchase-status")
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 20)
    }

    private var buyButton: some View {
        Button {
            Task { await storeManager.purchase() }
        } label: {
            Group {
                if storeManager.isPurchasing || storeManager.proProduct == nil {
                    ProgressView()
                        .tint(.white)
                } else if let product = storeManager.proProduct {
                    Text("Unlock Pro \u{2014} \(product.displayPrice)")
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, 12)
            .background(Theme.levelPurple, in: RoundedRectangle(cornerRadius: Theme.chipCornerRadius))
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .disabled(storeManager.proProduct == nil || storeManager.isPurchasing)
    }
}

// MARK: - Inline Pro Prompt

struct ProPromptCard: View {
    let feature: ProFeature
    @State private var showUpgrade = false

    var body: some View {
        Button { showUpgrade = true } label: {
            HStack(spacing: 10) {
                Image(systemName: feature.icon)
                    .font(.title3)
                    .foregroundStyle(Theme.xpGold)
                VStack(alignment: .leading, spacing: 2) {
                    Text(feature.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Upgrade to Pro to unlock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.xpGold)
            }
            .padding(12)
            .background(Theme.xpFill.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showUpgrade) {
            ProUpgradeView()
        }
    }
}
