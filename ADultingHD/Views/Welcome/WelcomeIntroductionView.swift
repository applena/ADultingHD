import SwiftUI

/// Onboarding's steps and back history. Creating a home is Name → Pick
/// chores; joining is Name → Join. Both end on the real dashboard, which
/// coaches the first completion (see `FirstChoreCoach`).
struct WelcomeOnboardingFlow {
    enum Route: Equatable {
        case creating
        case pendingInvite(id: String, householdName: String, inviterName: String?)
        case joined(householdID: UUID, householdName: String, inviterName: String?)

        var isJoining: Bool {
            if case .creating = self { return false }
            return true
        }

        var householdName: String? {
            switch self {
            case .creating: nil
            case .pendingInvite(_, let householdName, _), .joined(_, let householdName, _): householdName
            }
        }

        var inviterName: String? {
            switch self {
            case .creating: nil
            case .pendingInvite(_, _, let inviterName), .joined(_, _, let inviterName): inviterName
            }
        }

        var pendingInviteID: String? {
            guard case .pendingInvite(let id, _, _) = self else { return nil }
            return id
        }
    }

    enum Step: String, Equatable {
        case playerName
        case chores
        case joinHousehold

        var accessibilityID: String {
            switch self {
            case .playerName: "player-name"
            case .chores: "suggestions"
            case .joinHousehold: "join-household"
            }
        }
    }

    private(set) var route: Route = .creating
    private(set) var current: Step = .playerName
    private(set) var history: [Step] = []
    var canGoBack: Bool { !history.isEmpty }
    var isLastStep: Bool { current == progressSteps.last }

    var progressSteps: [Step] {
        route.isJoining ? [.playerName, .joinHousehold] : [.playerName, .chores]
    }

    var progressPosition: Int {
        (progressSteps.firstIndex(of: current) ?? 0) + 1
    }

    /// Starts `route`, resuming at `step` (saved before a relaunch) when the
    /// route has it.
    mutating func start(_ route: Route, resumingAt step: Step? = nil) {
        self.route = route
        current = .playerName
        history = []
        if let step, step != .playerName, progressSteps.contains(step) {
            history = [.playerName]
            current = step
        }
    }

    mutating func markInviteAccepted(_ household: Household) {
        route = .joined(
            householdID: household.id,
            householdName: household.name,
            inviterName: household.inviterName
        )
    }

    mutating func advance() {
        let steps = progressSteps
        guard let index = steps.firstIndex(of: current), index + 1 < steps.count else { return }
        history.append(current)
        current = steps[index + 1]
    }

    mutating func back() {
        guard let previous = history.popLast() else { return }
        current = previous
    }
}

private struct OnboardingPagePresentation {
    let title: String
    let subtitle: String
    let imageName: String?
    let imageLabel: String?
}

/// First-run setup: a name, then either a few starter chores or the
/// household you were invited to. Progress survives a relaunch.
struct WelcomeIntroductionView: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var flow = WelcomeOnboardingFlow()
    @State private var didConfigureFlow = false
    @State private var isSaving = false
    @State private var joinError: HouseholdShareDiagnostic?
    @State private var mergeSourceID: UUID?
    @State private var selectedStarterTaskNames: Set<String> = []
    @State private var visibleStarterTaskCount = 5
    @State private var spaceFilter: Set<HomeLocation> = []
    @State private var customChoreName = ""
    @State private var customChores: [HouseholdTask] = []
    @State private var confirmLeaveJoinedHousehold = false
    @FocusState private var nameFieldFocused: Bool
    @AppStorage(PrefKey.onboardingPlayerName) private var playerName = ""
    @AppStorage(PrefKey.onboardingStep) private var savedStep = ""

    let width: CGFloat
    let height: CGFloat
    let onComplete: () -> Void

    /// Spaces offered as filters. With none chosen, suggestions come from
    /// the rooms most homes have.
    private static let defaultSpaces: Set<HomeLocation> = [.kitchen, .bathroom, .bedroom, .livingRoom, .laundryRoom]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                artwork
                    .id(flow.current)
                    .transition(.opacity)
                heading
                pageContent
            }
            .frame(width: contentWidth)
            .padding(.horizontal, compactLayout ? 16 : 28)
            .padding(.top, 16)
            .padding(.bottom, 24)
            .frame(minHeight: max(0, height - 168), alignment: .center)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("onboarding-page-\(flow.current.accessibilityID)")
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) { actions }
        .onAppear(perform: prepareDefaults)
        .onChange(of: dataStore.hasExistingUserData, initial: true) { _, _ in
            skipSetupForReturningUser()
        }
        .confirmationDialog(
            "Leave \(joiningHouseholdName)?",
            isPresented: $confirmLeaveJoinedHousehold,
            titleVisibility: .visible
        ) {
            Button("Leave and Create My Own", role: .destructive) { leaveJoinedHousehold() }
            Button("Stay", role: .cancel) {}
        } message: {
            Text("You'll stop seeing this household's chores on this device. You can be invited again later.")
        }
        .onChange(of: dataStore.pendingOnboardingShare?.id) { _, shareID in
            mergeSourceID = nil
            if shareID != nil {
                updateFlow { $0.start(routeFromStore) }
            }
        }
        .onChange(of: suggestionSpaces) { _, _ in prepareStarterChores() }
    }

    private var compactLayout: Bool { width < 600 }

    private var contentWidth: CGFloat {
        let sidePadding: CGFloat = compactLayout ? 32 : 56
        return min(max(width - sidePadding, 0), Theme.onboardingContentMaxWidth)
    }

    private var routeFromStore: WelcomeOnboardingFlow.Route {
        if let pending = dataStore.pendingOnboardingShare {
            return .pendingInvite(
                id: pending.id,
                householdName: pending.householdName,
                inviterName: pending.inviterName
            )
        }
        let household = dataStore.activeHousehold
        if !household.ownerIsCurrentUser {
            return .joined(
                householdID: household.id,
                householdName: household.name,
                inviterName: household.inviterName
            )
        }
        return .creating
    }

    private var trimmedName: String { playerName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var joiningHouseholdName: String {
        flow.route.householdName ?? "Shared Home"
    }

    private var inviterDisplayName: String {
        guard let inviterName = flow.route.inviterName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !inviterName.isEmpty else {
            return "the home owner"
        }
        return inviterName
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if flow.canGoBack {
                    Button {
                        updateFlow { $0.back() }
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .disabled(isSaving)
                    .accessibilityIdentifier("onboarding-back-action")
                } else {
                    Label("ADultingHD", systemImage: "house.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                }

                Spacer(minLength: 0)

                Text("\(flow.progressPosition) of \(flow.progressSteps.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    // The progress bar below speaks "Step N of M".
                    .accessibilityHidden(true)
            }

            ProgressView(
                value: Double(flow.progressPosition),
                total: Double(flow.progressSteps.count)
            )
            .tint(Theme.adventureBlue)
            .accessibilityLabel("Onboarding progress")
            .accessibilityValue("Step \(flow.progressPosition) of \(flow.progressSteps.count)")
        }
    }

    private var presentation: OnboardingPagePresentation {
        switch flow.current {
        case .playerName:
            OnboardingPagePresentation(
                title: "Welcome! What is your name?",
                subtitle: "Every chore you finish earns XP, builds your streak, and levels you up. Your name goes on your progress.",
                imageName: "Onboarding/WelcomeHeroV1",
                imageLabel: "A warmly lit cutaway home with a glowing path running through every room."
            )
        case .chores:
            OnboardingPagePresentation(
                title: "Pick a few easy wins.",
                subtitle: "They'll be waiting on your home screen. Finish one to earn your first XP.",
                imageName: nil,
                imageLabel: nil
            )
        case .joinHousehold:
            OnboardingPagePresentation(
                title: "Join \(joiningHouseholdName).",
                subtitle: "\(inviterDisplayName) invited you to share chores, assignments, and progress in one household.",
                imageName: "Onboarding/SharedHouseholdV1",
                imageLabel: "Household members sharing dishes, laundry, and recycling from one cozy home."
            )
        }
    }

    @ViewBuilder
    private var artwork: some View {
        if let imageName = presentation.imageName {
            Image(imageName)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity)
                .frame(height: compactLayout ? 220 : 300)
                .clipShape(RoundedRectangle(cornerRadius: Theme.onboardingArtworkCornerRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: Theme.onboardingArtworkCornerRadius)
                        .strokeBorder(Theme.adventureBlue.opacity(0.12))
                }
                .shadow(color: Theme.adventureBlue.opacity(0.12), radius: 16, y: 8)
                .accessibilityLabel(presentation.imageLabel ?? "Onboarding illustration")
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(presentation.title)
                .font(.system(.largeTitle, design: .rounded).weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Text(presentation.subtitle)
                .font(.title3)
                .foregroundStyle(colorSchemeContrast == .increased ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch flow.current {
        case .playerName:
            inputField(
                "What's your name?",
                icon: "person.fill",
                text: $playerName,
                accessibilityID: "onboarding-player-name-field"
            )
            .focused($nameFieldFocused)
            .onSubmit {
                guard !primaryButtonDisabled else { return }
                handlePrimaryAction()
            }
        case .chores:
            VStack(alignment: .leading, spacing: 16) {
                spaceFilterChips
                StarterChorePickerView(
                    tasks: starterSuggestions,
                    selectedTaskNames: $selectedStarterTaskNames,
                    visibleTaskCount: $visibleStarterTaskCount
                )
                customChoreEntry
            }
        case .joinHousehold:
            if flow.route.pendingInviteID != nil {
                HouseholdChoreSourcePicker(
                    sources: dataStore.onboardingMergeSources, selection: $mergeSourceID
                )
                .disabled(isSaving)
            }
            if let joinError {
                HouseholdErrorDetails(diagnostic: joinError)
            } else {
                Label(
                    "Your name will appear as \(trimmedName).",
                    systemImage: "person.crop.circle.badge.checkmark"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            }
        }
    }

    /// Optional filters: tap a space to see chores for it.
    private var spaceFilterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(HomeLocation.primaryCases) { location in
                    let selected = spaceFilter.contains(location)
                    Button {
                        if selected { spaceFilter.remove(location) } else { spaceFilter.insert(location) }
                    } label: {
                        Label(location.rawValue, systemImage: location.icon)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(
                                selected ? Theme.adventureBlue : Theme.adventureBlue.opacity(0.10),
                                in: Capsule()
                            )
                            .foregroundStyle(selected ? .white : Theme.adventureBlue)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("onboarding-location-\(location.id)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .accessibilityLabel("Filter suggestions by space")
    }

    private var customChoreEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                inputField(
                    "Add your own chore",
                    icon: "plus",
                    text: $customChoreName,
                    accessibilityID: "onboarding-custom-chore-field"
                )
                .onSubmit(addCustomChore)
                Button("Add", action: addCustomChore)
                    .buttonStyle(.bordered)
                    .disabled(customChoreName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("onboarding-add-custom-chore")
            }
            ForEach(customChores) { chore in
                HStack {
                    Label(chore.name, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Theme.successGreen)
                    Spacer()
                    Button {
                        customChores.removeAll { $0.id == chore.id }
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(chore.name)")
                }
                .font(.subheadline)
            }
        }
    }

    private func inputField(
        _ label: String,
        icon: String,
        text: Binding<String>,
        accessibilityID: String
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.adventureBlue)
                .frame(width: 24)
                .accessibilityHidden(true)

            TextField(label, text: text)
                .font(.body)
                .textFieldStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityIdentifier(accessibilityID)
                #if os(iOS)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.words)
                .submitLabel(.continue)
                #endif
        }
        .padding(.horizontal, 14)
        .frame(minHeight: Theme.controlHeight)
        .background(.background, in: RoundedRectangle(cornerRadius: Theme.chipCornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.chipCornerRadius)
                .strokeBorder(Theme.adventureBlue.opacity(0.16))
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch flow.current {
        case .joinHousehold:
            WelcomeActionBar(
                title: mergeSourceID == nil ? "Join \(joiningHouseholdName)" : "Join and merge chores",
                action: handlePrimaryAction,
                isDisabled: primaryButtonDisabled,
                showsProgress: isSaving,
                secondaryTitle: "Create my own household instead",
                secondaryAction: leaveInvitedHousehold,
                secondaryIsDisabled: isSaving
            )
        case .chores:
            WelcomeActionBar(
                title: choreCount == 0 ? "Pick a chore to start" : "Add \(choreCount) \(choreCount == 1 ? "chore" : "chores") and start",
                action: handlePrimaryAction,
                isDisabled: primaryButtonDisabled,
                showsProgress: isSaving,
                secondaryTitle: "Skip for now",
                secondaryAction: { finishCreating(seeding: false) },
                secondaryIsDisabled: isSaving
            )
        case .playerName:
            WelcomeActionBar(
                title: "Continue",
                action: handlePrimaryAction,
                isDisabled: primaryButtonDisabled,
                showsProgress: isSaving
            )
        }
    }

    private var choreCount: Int { selectedStarterTaskNames.count + customChores.count }

    private var primaryButtonDisabled: Bool {
        if isSaving { return true }
        return switch flow.current {
        case .playerName: trimmedName.isEmpty
        case .chores: choreCount == 0
        case .joinHousehold: false
        }
    }

    private func prepareDefaults() {
        if playerName.isEmpty {
            let suggested = UserProfile.defaultPlayerName()
            let current = dataStore.profile.name
            playerName = !current.isEmpty && current != "Player 1" ? current : suggested
        }
        guard !didConfigureFlow else { return }
        didConfigureFlow = true
        let route = routeFromStore
        // Already in a household someone else owns (joined, then quit before
        // setup ended): never show the join page again.
        if case .joined = route {
            finishOnboarding()
            return
        }
        flow.start(route, resumingAt: WelcomeOnboardingFlow.Step(rawValue: savedStep))
        prepareStarterChores()
        #if os(iOS)
        if flow.current == .playerName { nameFieldFocused = true }
        #endif
    }

    private var suggestionSpaces: Set<HomeLocation> {
        spaceFilter.isEmpty ? Self.defaultSpaces : spaceFilter
    }

    private var starterSuggestions: [CatalogTask] {
        onboardingRecommendedCatalogTasks(for: suggestionSpaces)
    }

    /// Starts each list with three chores picked; the user can change them.
    private func prepareStarterChores() {
        visibleStarterTaskCount = 5
        let suggestions = starterSuggestions
        selectedStarterTaskNames = selectedStarterTaskNames.filter { name in suggestions.contains { $0.name == name } }
        if selectedStarterTaskNames.isEmpty {
            selectedStarterTaskNames = Set(suggestions.prefix(3).map(\.name))
        }
    }

    private func addCustomChore() {
        guard let chore = makeOnboardingCustomTask(named: customChoreName),
              !customChores.contains(where: { $0.name.caseInsensitiveCompare(chore.name) == .orderedSame }) else { return }
        customChores.append(chore)
        customChoreName = ""
    }

    private func handlePrimaryAction() {
        switch flow.current {
        case .playerName: persistPlayerNameAndAdvance()
        case .chores: finishCreating(seeding: true)
        case .joinHousehold: acceptInvitedHousehold()
        }
    }

    private func persistPlayerNameAndAdvance() {
        guard !trimmedName.isEmpty, !isSaving else { return }
        if flow.route.isJoining {
            advance()
            return
        }
        isSaving = true
        joinError = nil
        Task { @MainActor in
            await dataStore.renameActiveProfile(to: trimmedName)
            isSaving = false
            advance()
        }
    }

    /// The household is named only now, as "<Name>'s Home", so an invite
    /// opened earlier in setup still replaces the untouched bootstrap.
    private func finishCreating(seeding: Bool) {
        guard !isSaving else { return }
        let starter = seeding ? starterSuggestions.filter { selectedStarterTaskNames.contains($0.name) } : []
        let custom = seeding ? customChores : []
        let name = trimmedName
        isSaving = true
        Task { @MainActor in
            await dataStore.nameOnboardingHousehold(for: name)
            if !starter.isEmpty || !custom.isEmpty {
                await dataStore.seedOnboardingTasks(recommendedTasks: starter, customTasks: custom)
            }
            isSaving = false
            finishOnboarding()
        }
    }

    private func acceptInvitedHousehold() {
        guard flow.route.isJoining, !isSaving else { return }
        let name = trimmedName
        let pendingInviteID = flow.route.pendingInviteID
        let sourceID = mergeSourceID
        isSaving = true
        joinError = nil
        Task { @MainActor in
            do {
                if let pendingInviteID {
                    try await dataStore.acceptPendingOnboardingShare(
                        id: pendingInviteID, displayName: name, mergeFrom: sourceID
                    )
                    guard flow.route.pendingInviteID == pendingInviteID else {
                        isSaving = false
                        return
                    }
                    flow.markInviteAccepted(dataStore.activeHousehold)
                } else {
                    await dataStore.renameActiveProfile(to: name)
                }
                isSaving = false
                finishOnboarding()
            } catch {
                isSaving = false
                if flow.route.pendingInviteID == pendingInviteID {
                    joinError = householdShareDiagnostic(for: error, context: sourceID == nil ? .join : .merge)
                }
            }
        }
    }

    private func leaveInvitedHousehold() {
        guard !isSaving else { return }
        joinError = nil
        switch flow.route {
        case .pendingInvite:
            dataStore.declinePendingOnboardingShare()
            resetToCreatingFlow()
        case .joined:
            confirmLeaveJoinedHousehold = true
        case .creating:
            break
        }
    }

    private func leaveJoinedHousehold() {
        guard !isSaving, case .joined = flow.route else { return }
        isSaving = true
        Task { @MainActor in
            await dataStore.leaveJoinedHouseholdForOnboarding()
            isSaving = false
            resetToCreatingFlow()
        }
    }

    /// A returning user (reinstall, new device, or data that synced down
    /// while this screen is up) goes straight to the app instead of through
    /// first-run setup, which would otherwise rename and add to their data.
    /// Only checked before the user has started the flow, so the flow's own
    /// changes (starter chores) never cut it short.
    private func skipSetupForReturningUser() {
        guard dataStore.hasExistingUserData,
              !flow.canGoBack, !isSaving,
              dataStore.pendingOnboardingShare == nil else { return }
        savedStep = ""
        onComplete()
    }

    /// Hands over to the real dashboard, which coaches the first completion.
    private func finishOnboarding() {
        savedStep = ""
        UserDefaults.standard.set(true, forKey: PrefKey.firstChoreCoachPending)
        onComplete()
    }

    private func resetToCreatingFlow() {
        spaceFilter.removeAll()
        updateFlow { $0.start(.creating) }
    }

    private func advance() {
        updateFlow { $0.advance() }
    }

    private func updateFlow(_ update: (inout WelcomeOnboardingFlow) -> Void) {
        if reduceMotion {
            update(&flow)
        } else {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) {
                update(&flow)
            }
        }
        savedStep = flow.current.rawValue
    }
}
