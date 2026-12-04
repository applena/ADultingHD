import SwiftUI

struct ContentView: View {
    @Environment(DataStore.self) private var dataStore
    @AppStorage(PrefKey.hasCompletedOnboarding) private var hasCompletedOnboarding = false

    var body: some View {
        Group {
            if !dataStore.isLoaded {
                VStack(spacing: 12) {
                    ProgressView()
                        .scaleEffect(1.5)
                    Text("Loading your adventure...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if let error = dataStore.invitationLinkError {
                ContentUnavailableView {
                    Label("Couldn't open invite", systemImage: "envelope.badge")
                } description: {
                    Text(error)
                } actions: {
                    Button("Back to households") { dataStore.invitationLinkError = nil }
                }
                .accessibilityIdentifier("household-invitation-link-error")
            } else if let invitation = dataStore.pendingHouseholdInvitation {
                HouseholdInvitationView(invitation: invitation)
                    .id(invitation.id)
            } else {
                regularContent
            }
        }
        .alert("Couldn't open household invite", isPresented: Binding(
            get: { dataStore.invitationLinkError != nil },
            set: { if !$0 { dataStore.invitationLinkError = nil } }
        )) {
            Button("OK", role: .cancel) { dataStore.invitationLinkError = nil }
        } message: {
            Text(dataStore.invitationLinkError ?? "Open the invitation link again to try joining.")
        }
    }

    /// Replacing this subtree with the invitation page also removes sheets
    /// presented by its screens, so an open editor cannot cover an invite.
    private var regularContent: some View {
        Group {
            if !hasCompletedOnboarding {
                WelcomeView {
                    withAnimation(.spring(response: 0.5)) {
                        hasCompletedOnboarding = true
                    }
                }
            } else {
                Group {
                    #if os(macOS)
                    MacContentView()
                    #else
                    IOSContentView()
                    #endif
                }
                .celebrationOverlay(type: dataStore.celebrationType, onDismiss: {
                    dataStore.celebrationType = nil
                })
            }
        }
        .sheet(item: Binding(
            get: { hasCompletedOnboarding ? dataStore.pendingNameClash : nil },
            set: { if dataStore.pendingHouseholdInvitation == nil { dataStore.pendingNameClash = $0 } }
        )) { clash in
            NameClashSheet(clash: clash)
        }
    }
}

// MARK: - macOS Layout

#if os(macOS)
struct MacContentView: View {
    @Environment(DataStore.self) private var dataStore
    @State private var selectedTab: SidebarTab = .home

    enum SidebarTab: String, CaseIterable, Identifiable {
        case home = "Home"
        case tasks = "Tasks"
        case schedule = "Schedule"
        case leaderboard = "Leaderboard"
        case stats = "Stats"
        case profile = "Profile"
        case settings = "Settings"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .home: "house.fill"
            case .tasks: "checklist"
            case .schedule: "calendar"
            case .leaderboard: "trophy.fill"
            case .stats: "chart.bar.fill"
            case .profile: "person.crop.circle.fill"
            case .settings: "gear"
            }
        }
    }

    var body: some View {
        if #available(macOS 15, *) {
            tabLayout
        } else {
            splitLayout
        }
    }

    /// One `NavigationStack` per sidebar item, kept alive by `TabView`, so
    /// switching items and back restores search text, filters, and pushed
    /// screens. Each stack is keyed on the active household so a switch pops
    /// back to the root instead of showing the previous household's data.
    @available(macOS 15, *)
    private var tabLayout: some View {
        TabView(selection: $selectedTab) {
            ForEach(SidebarTab.allCases) { tab in
                Tab(tab.rawValue, systemImage: tab.icon, value: tab) {
                    NavigationStack { tab.rootView }
                        .id(dataStore.activeHouseholdId)
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabViewSidebarHeader {
            HouseholdSwitcher()
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// macOS 14 fallback: the detail stack is rebuilt per selection.
    private var splitLayout: some View {
        NavigationSplitView {
            List(SidebarTab.allCases, selection: $selectedTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .tag(tab)
            }
            .navigationTitle("ADultingHD")
            .safeAreaInset(edge: .top, spacing: 0) {
                HouseholdSwitcher()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
            }
        } detail: {
            NavigationStack { selectedTab.rootView }
                .id("\(selectedTab.id)-\(dataStore.activeHouseholdId)")
        }
    }
}

extension MacContentView.SidebarTab {
    @ViewBuilder
    var rootView: some View {
        switch self {
        case .home: DashboardView()
        case .tasks: TaskListView()
        case .schedule: ScheduleView()
        case .leaderboard: HouseholdView()
        case .stats: StatsView()
        case .profile: ProfileView()
        case .settings: SettingsView()
        }
    }
}
#endif

// MARK: - iOS Layout

#if os(iOS)
struct IOSContentView: View {
    @Environment(DataStore.self) private var dataStore

    var body: some View {
        // Each stack is keyed on the active household: switching households
        // pops every tab to its root and dismisses sheets presented from it,
        // so no screen keeps showing the previous household's data.
        let household = dataStore.activeHouseholdId
        TabView {
            NavigationStack { DashboardView() }
                .id(household)
                .tabItem { Label("Home", systemImage: "house.fill") }

            NavigationStack { TaskListView() }
                .id(household)
                .tabItem { Label("Tasks", systemImage: "checklist") }

            NavigationStack { ScheduleView() }
                .id(household)
                .tabItem { Label("Schedule", systemImage: "calendar") }

            NavigationStack { HouseholdView() }
                .id(household)
                .tabItem { Label("Leaderboard", systemImage: "trophy.fill") }

            NavigationStack { ProfileView() }
                .id(household)
                .tabItem { Label("Profile", systemImage: "person.crop.circle.fill") }
        }
        .tint(Theme.hearthGold)
        .toolbarBackground(Theme.adventureBlue, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
        .toolbarColorScheme(.dark, for: .tabBar)
    }
}
#endif
