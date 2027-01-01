import SwiftUI
import CloudKit

@main
struct ADultingHDApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    @State private var dataStore: DataStore
    @State private var notificationManager: NotificationManager
    @State private var storeManager: StoreManager
    @StateObject private var incomingShareInbox = IncomingShareInbox.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let notificationManager = NotificationManager()
        _notificationManager = State(initialValue: notificationManager)
        let storeManager = StoreManager()
        _storeManager = State(initialValue: storeManager)
        #if DEBUG
        if LaunchArgument.usesFixture {
            _dataStore = State(initialValue: LaunchArgument.fixture.makeDataStore())
            return
        }
        #endif
        let dataStore = DataStore()
        _dataStore = State(initialValue: dataStore)
        guard !ProcessInfo.processInfo.isRunningUnitTests else { return }
        // Here rather than in the view's task: a background launch for a push
        // may never run it.
        NotificationPresenter.install()
        dataStore.configure(notificationManager: notificationManager)
        dataStore.unlocksAllAchievements = { storeManager.unlocks(.achievements) }
        RemoteCloudKitChange.handler = { await dataStore.handleRemoteCloudKitChange() }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                #if DEBUG
                .modifier(HouseholdInvitationPreviewAppearance())
                #endif
                .defaultAppStorage(dataStore.defaults)
                .environment(dataStore)
                .environment(notificationManager)
                .environment(storeManager)
                .task {
                    #if DEBUG
                    if LaunchArgument.usesFixture {
                        // A window can start another task during the same
                        // launch. Keep the fixture and its identity intact.
                        guard !dataStore.isLoaded, !dataStore.reloads.isRunning else { return }
                        await dataStore.load()
                        HouseholdInvitationPreview.stageIfRequested(in: dataStore)
                        dataStore.startDayRolloverObserver()
                        return
                    }
                    #endif
                    // Entitlement first: it is local, while the steps below
                    // can wait on a CloudKit pull.
                    Task { await storeManager.refreshEntitlement() }
                    // A push may already be loading; `load()` would return
                    // before the data is there.
                    await dataStore.reloads.waitUntilIdle()
                    await dataStore.load()
                    // Household activity alerts are one-shot and are dropped
                    // while permission is unknown, so resolve it before the
                    // CloudKit pulls below can detect activity.
                    await notificationManager.checkAuthorizationStatus()
                    ICloudMonitor.shared.start()
                    dataStore.startSyncObserver()
                    await processIncomingHouseholdShares()
                    await dataStore.resumeHouseholdSharing()
                    dataStore.startDayRolloverObserver()
                    await storeManager.loadProducts()
                }
                // Upgrading unlocks what was already earned.
                .onChange(of: storeManager.unlocks(.achievements)) {
                    Task { await dataStore.unlockEarnedAchievements() }
                }
                // CloudKit can call the AppDelegate after the startup task has
                // already drained the inbox. Observe later deliveries as well
                // so a cold-launch invite cannot fall through to the normal
                // create-a-household onboarding route.
                .onChange(of: incomingShareInbox.pending.count) { _, _ in
                    Task { @MainActor in
                        await processIncomingHouseholdShares()
                    }
                }
                .onContinueUserActivity(ShareAcceptance.activityType) { activity in
                    incomingShareInbox.enqueue(activity)
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    incomingShareInbox.enqueue(activity)
                }
                .onOpenURL { url in
                    incomingShareInbox.enqueue(url)
                }
                // Catches a calendar-day rollover that happened while the
                // app was backgrounded/suspended — the NSCalendarDayChanged
                // observer only fires while running, so resume needs its
                // own check.
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        Task { await dataStore.refreshForCurrentDay() }
                        guard !LaunchArgument.usesFixture else { return }
                        // Notification permission may have been granted or
                        // revoked in system Settings while backgrounded;
                        // an actual flip re-plans reminders via the
                        // isAuthorized didSet. Resolve it before the pull so
                        // household alerts see the current permission.
                        Task {
                            await notificationManager.checkAuthorizationStatus()
                            if dataStore.isLoaded {
                                await dataStore.resumeHouseholdSharing()
                            }
                        }
                    }
                }
        }
        #if os(macOS)
        .defaultSize(width: 1000, height: 700)
        #endif
    }

    @MainActor
    private func processIncomingHouseholdShares() async {
        // A delivery that arrives while DataStore.load() is running stays in
        // the inbox. The startup task drains it once loading completes.
        guard !LaunchArgument.usesFixture, dataStore.isLoaded, incomingShareInbox.beginProcessing() else { return }
        defer { incomingShareInbox.endProcessing() }
        while let invitation = incomingShareInbox.next() {
            switch invitation {
            case .metadata(let metadata):
                dataStore.stageIncomingHouseholdShare(metadata)
            case .url(let url):
                await dataStore.stageIncomingHouseholdShare(url: url)
            }
        }
    }
}
