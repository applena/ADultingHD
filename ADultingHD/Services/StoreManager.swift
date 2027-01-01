import StoreKit
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "StoreManager")

@Observable
@MainActor
final class StoreManager {
    static let proProductID = "net.shadowpuppet.ADultingHD.pro"
    nonisolated static let freeCustomTaskLimit = 5

    nonisolated static let freeAchievementIDs: Set<String> = [
        "first_task", "ten_tasks", "streak_3", "early_bird", "five_in_day"
    ]

    /// Starts from the last entitlement check so a Pro user's first frame is
    /// right even offline; `refreshEntitlement()` corrects it either way.
    private(set) var isPro: Bool
    private(set) var proProduct: Product?
    private enum ProductLoad { case notStarted, loading, finished }
    private var productLoad = ProductLoad.notStarted
    var isLoadingProducts: Bool { productLoad == .loading }
    private(set) var purchaseState: PurchaseState = .idle

    /// What the paywall shows after the user acts. Every outcome is
    /// visible; none silently returns to idle.
    enum PurchaseState: Equatable {
        case idle, purchasing, restoring
        case purchased, restored, nothingToRestore
        case pending
        case failed(String)

        var message: String? {
            switch self {
            case .idle, .purchasing: nil
            case .restoring: "Restoring…"
            case .purchased: "You're Pro. Thank you!"
            case .restored: "Pro restored."
            case .nothingToRestore: "No purchase found for this Apple ID."
            case .pending: "Waiting for approval. Pro unlocks as soon as it's approved."
            case .failed(let message): message
            }
        }

        var isError: Bool {
            switch self {
            case .failed, .nothingToRestore: true
            default: false
            }
        }
    }

    var isPurchasing: Bool { purchaseState == .purchasing || purchaseState == .restoring }

    /// Products were asked for and the App Store didn't answer.
    var productsUnavailable: Bool { proProduct == nil && productLoad == .finished }

    private var transactionListener: Task<Void, Never>?
    private let isDemoMode = LaunchArgument.usesFixture

    init() {
        isPro = isDemoMode || UserDefaults.standard.bool(forKey: PrefKey.lastKnownPro)
        if !isDemoMode {
            transactionListener = listenForTransactions()
        }
    }

    /// Every Pro gate asks this, and the paywall lists the same cases, so
    /// the two can't drift apart.
    func unlocks(_ feature: ProFeature) -> Bool { isPro }

    func canCreateCustomTask(existingCount: Int) -> Bool {
        unlocks(.customTasks) || existingCount < Self.freeCustomTaskLimit
    }

    func loadProducts() async {
        productLoad = .loading
        defer { productLoad = .finished }
        do {
            let products = try await Product.products(for: [Self.proProductID])
            proProduct = products.first
            logger.info("Loaded product: \(self.proProduct?.displayName ?? "none")")
        } catch {
            logger.error("Failed to load products: \(error)")
        }
        await refreshEntitlement()
    }

    func purchase() async {
        guard let product = proProduct else { return }
        purchaseState = .purchasing

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try verification.payloadValue
                await transaction.finish()
                setPro(true)
                purchaseState = .purchased
                logger.info("🎉 Pro unlocked")
            case .pending:
                purchaseState = .pending
                logger.info("⏳ Purchase pending")
            case .userCancelled:
                purchaseState = .idle
            @unknown default:
                purchaseState = .idle
            }
        } catch {
            purchaseState = .failed("Purchase failed. Please try again.")
            logger.error("Purchase error: \(error)")
        }
    }

    func restorePurchases() async {
        purchaseState = .restoring
        do {
            try await AppStore.sync()
        } catch StoreKitError.userCancelled {
            purchaseState = .idle
            return
        } catch {
            logger.error("Restore failed: \(error)")
            purchaseState = .failed("Couldn't reach the App Store. Check your connection and try again.")
            return
        }
        await refreshEntitlement()
        purchaseState = isPro ? .restored : .nothingToRestore
    }

    /// Clears a shown outcome, e.g. when the paywall closes.
    func clearPurchaseOutcome() {
        if !isPurchasing { purchaseState = .idle }
    }

    /// Reads the device's StoreKit transactions (no network needed), so the
    /// app runs it first at launch, before any CloudKit work. A refund or
    /// revocation downgrades here.
    func refreshEntitlement() async {
        if isDemoMode { return }
        guard let result = await Transaction.latest(for: Self.proProductID),
              let transaction = try? result.payloadValue,
              transaction.revocationDate == nil else {
            setPro(false)
            return
        }
        setPro(true)
    }

    private func setPro(_ value: Bool) {
        isPro = value
        UserDefaults.standard.set(value, forKey: PrefKey.lastKnownPro)
    }

    private func listenForTransactions() -> Task<Void, Never> {
        Task.detached { [weak self] in
            for await result in Transaction.updates {
                if let transaction = try? result.payloadValue {
                    await transaction.finish()
                    await self?.refreshEntitlement()
                }
            }
        }
    }
}

/// Everything Pro unlocks. The paywall lists these and each gate calls
/// `StoreManager.unlocks(_:)` with one, so a claim always has a gate.
enum ProFeature: CaseIterable {
    case households, analytics, achievements, heroAvatars, customTasks, seasonal, shoppingList, backup

    var icon: String {
        switch self {
        case .households: "house.lodge.fill"
        case .analytics: "chart.bar.fill"
        case .achievements: "medal.fill"
        case .heroAvatars: "paintpalette.fill"
        case .customTasks: "plus.circle.fill"
        case .seasonal: "leaf.fill"
        case .shoppingList: "list.clipboard.fill"
        case .backup: "square.and.arrow.up"
        }
    }

    var title: String {
        switch self {
        case .households: "More Households"
        case .analytics: "Pro Analytics"
        case .achievements: "All \(allAchievements.count) Achievements"
        case .heroAvatars: "Hero Avatars"
        case .customTasks: "Unlimited Custom Tasks"
        case .seasonal: "Seasonal Suggestions"
        case .shoppingList: "Shopping List Export"
        case .backup: "Data Export & Import"
        }
    }

    var detail: String {
        switch self {
        case .households: "Keep separate chore lists for a second home, office, or cabin"
        case .analytics: "XP per day, completion trends, and room breakdown charts"
        case .achievements: "Free players can earn \(StoreManager.freeAchievementIDs.count); Pro opens the rest"
        case .heroAvatars: "\(avatarShopItems.filter { $0.tier == .hero }.count) hero characters to buy with your coins"
        case .customTasks: "Free players can add \(StoreManager.freeCustomTaskLimit) of their own tasks"
        case .seasonal: "Chore ideas for the current season on your dashboard. Turn on Seasonal Task Suggestions in Settings."
        case .shoppingList: "Share your supply shopping list"
        case .backup: "Back up and restore your progress"
        }
    }
}
