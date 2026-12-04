import SwiftUI
import StoreKit
#if os(iOS)
import MessageUI
#endif

struct SettingsView: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(NotificationManager.self) private var notificationManager
    @Environment(StoreManager.self) private var storeManager

    @AppStorage(PrefKey.showSeasonalSection) private var showSeasonalSection = false
    @SceneStorage("settingsTab") private var selectedTab: SettingsTab = .general
    @State private var showResetConfirm = false
    @State private var isSyncing = false
    @State private var lastSync: (date: Date, succeeded: Bool)?
    @State private var resetError: String?
    @State private var showImportPicker = false
    @State private var importOutcome: ImportOutcome?
    @State private var pendingImport: PendingImport?
    @State private var exportError: String?
    @State private var isExporting = false
    @State private var showProUpgrade = false
    @State private var showWelcomeTour = false
    @State private var showRedeemCode = false
    @State private var editingPlayerName: String = ""
    #if os(iOS)
    @State private var showingMailComposer = false
    @State private var exportFile: BackupExportFile?
    @State private var exportDirectory: URL?
    @State private var exportCompletionError: String?
    #endif

    private static let feedbackEmail = "adultinghd@shadowpuppet.net"
    private static let privacyURL = URL(string: "https://adultinghd.shadowpuppet.net/privacy.html")!
    private static var notificationSettingsURL: URL? {
        #if os(iOS)
        URL(string: UIApplication.openNotificationSettingsURLString)
        #else
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        #endif
    }
    private static let termsURL = URL(string: "https://adultinghd.shadowpuppet.net/terms.html")!

    enum SettingsTab: String, CaseIterable, Identifiable {
        case general, household, pro, about
        var id: String { rawValue }
        var label: String {
            switch self {
            case .general: "General"
            case .household: "Household"
            case .pro: "Pro"
            case .about: "About"
            }
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    /// A `DatePicker`-compatible binding over a stored hour/minute pair on
    /// `NotificationManager` — shared by the daily-reminder and
    /// streak-warning time rows.
    private func timeBinding(
        hour: ReferenceWritableKeyPath<NotificationManager, Int>,
        minute: ReferenceWritableKeyPath<NotificationManager, Int>
    ) -> Binding<Date> {
        Binding(
            get: {
                let components = DateComponents(
                    hour: notificationManager[keyPath: hour],
                    minute: notificationManager[keyPath: minute]
                )
                return Calendar.current.date(from: components) ?? Date()
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                notificationManager[keyPath: hour] = comps.hour ?? 0
                notificationManager[keyPath: minute] = comps.minute ?? 0
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings Tab", selection: $selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 4)

            Group {
                switch selectedTab {
                case .general: generalTab
                case .household: householdTab
                case .pro: proTab
                case .about: aboutTab
                }
            }
        }
        .navigationTitle("Settings")
        .confirmationDialog("Reset All Data?", isPresented: $showResetConfirm) {
            Button("Reset Everything", role: .destructive) {
                Task {
                    do {
                        try await dataStore.resetAll()
                    } catch {
                        resetError = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("This permanently deletes local data and removes every household collaborator from CloudKit. If iCloud is unavailable, the reset may be cancelled to avoid leaving a collaborator with access you can no longer revoke.")
        }
        .alert("Couldn't reset data", isPresented: Binding(
            get: { resetError != nil },
            set: { if !$0 { resetError = nil } }
        )) {
            Button("OK", role: .cancel) { resetError = nil }
        } message: {
            Text(resetError ?? "The shared household could not be cleaned up.")
        }
        .fileImporter(isPresented: $showImportPicker, allowedContentTypes: [.json]) { result in
            handleImport(result)
        }
        .confirmationDialog(
            "Replace your data with this backup?",
            isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
            titleVisibility: .visible,
            presenting: pendingImport
        ) { pending in
            Button("Replace My Data", role: .destructive) { confirmImport(pending) }
            Button("Export Current Data First") {
                pendingImport = nil
                exportData()
            }
            Button("Cancel", role: .cancel) { pendingImport = nil }
        } message: { pending in
            Text(importConfirmationMessage(pending.backup))
        }
        .alert("Couldn't export backup", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "Please try exporting your backup again.")
        }
        .sheet(isPresented: $showProUpgrade) { ProUpgradeView() }
        #if os(iOS)
        .offerCodeRedemption(isPresented: $showRedeemCode) { result in
            Task { await storeManager.restorePurchases() }
        }
        #endif
        #if os(iOS)
        .fullScreenCover(isPresented: $showWelcomeTour) {
            welcomeTourReplay
        }
        .sheet(isPresented: $showingMailComposer) {
            MailComposer(
                recipient: Self.feedbackEmail,
                subject: "ADultingHD Feedback",
                body: "\n\n---\nApp: ADultingHD v\(appVersion) (\(buildNumber))\nDevice: \(UIDevice.current.model), iOS \(UIDevice.current.systemVersion)",
                onDismiss: { showingMailComposer = false }
            )
            .ignoresSafeArea()
        }
        .sheet(item: $exportFile, onDismiss: cleanupExport) { file in
            BackupShareSheet(url: file.url) { error in
                exportCompletionError = error
                exportFile = nil
            }
        }
        #else
        .sheet(isPresented: $showWelcomeTour) {
            welcomeTourReplay
                .frame(minWidth: 520, minHeight: 640)
        }
        #endif
    }

    // MARK: - General Tab

    private var generalTab: some View {
        Form {
            Section("Notifications") {
                if notificationManager.isAuthorized {
                    @Bindable var nm = notificationManager
                    Toggle("Daily Reminder", isOn: $nm.dailyReminderEnabled)
                    Toggle("Task Due Alerts", isOn: $nm.taskDueAlertsEnabled)
                    Text("A separate alert for each chore on the day it's due")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if notificationManager.reminderTimeIsUsed {
                        DatePicker("Reminder Time", selection: timeBinding(hour: \.reminderHour, minute: \.reminderMinute), displayedComponents: .hourAndMinute)
                    }
                    Toggle("Streak Protection", isOn: $nm.streakReminderEnabled)
                    if notificationManager.streakReminderEnabled {
                        DatePicker("Warning Time", selection: timeBinding(hour: \.streakReminderHour, minute: \.streakReminderMinute), displayedComponents: .hourAndMinute)
                    }
                    Text("Get an evening heads-up when your streak is one missed day from breaking")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Household Activity", isOn: $nm.householdActivityEnabled)
                    Text("Get notified when household members complete tasks or move up the leaderboard")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if notificationManager.isDenied {
                    Label("Notifications are turned off for ADultingHD", systemImage: "bell.slash")
                    Text("To get reminders, allow notifications for ADultingHD in Settings.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let url = Self.notificationSettingsURL {
                        Link(destination: url) {
                            Label("Open Notification Settings", systemImage: "gear")
                        }
                    }
                } else {
                    Button {
                        Task { await notificationManager.requestAuthorization() }
                    } label: {
                        Label("Enable Notifications", systemImage: "bell.badge")
                    }
                    Text("Get daily reminders about due tasks")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("iCloud Sync") {
                HStack(spacing: 10) {
                    Image(systemName: ICloudMonitor.shared.isICloud ? "icloud.fill" : "icloud.slash")
                        .foregroundStyle(ICloudMonitor.shared.isICloud ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ICloudMonitor.shared.isICloud ? "Syncing across devices" : "Sign in to iCloud to sync")
                            .font(.subheadline)
                        if isSyncing {
                            Text("Syncing…").font(.caption).foregroundStyle(.secondary)
                        } else if let lastSync {
                            Text(lastSync.succeeded
                                 ? "Synced \(lastSync.date.formatted(.relative(presentation: .named)))"
                                 : "Couldn't reach iCloud. Try again.")
                                .font(.caption)
                                .foregroundStyle(lastSync.succeeded ? Color.secondary : Theme.warningRed)
                        }
                    }
                    Spacer()
                    if ICloudMonitor.shared.isICloud {
                        Button {
                            Task {
                                isSyncing = true
                                let succeeded = await dataStore.syncNow()
                                lastSync = (Date(), succeeded)
                                isSyncing = false
                            }
                        } label: {
                            if isSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath.icloud")
                            }
                        }
                        .disabled(isSyncing)
                        .accessibilityLabel("Sync Now")
                    }
                }
            }

            Section("Stats") {
                LabeledContent("Tasks Completed", value: "\(dataStore.profile.totalTasksCompleted)")
                LabeledContent("Total XP", value: "\(dataStore.profile.totalXP)")
                LabeledContent("Level", value: "\(dataStore.profile.level) — \(dataStore.profile.levelTitle)")
                LabeledContent("Active / Total Tasks", value: "\(dataStore.activeTasks.count) / \(dataStore.tasks.count)")
                if let joinDate = dataStore.profile.joinDate as Date? {
                    LabeledContent("Member Since") { Text(joinDate, style: .date) }
                }
            }

            Section("Task Management") {
                NavigationLink { ManageTasksView() } label: {
                    Label("Manage Active Tasks", systemImage: "checklist")
                }
                if storeManager.isPro {
                    Toggle("Seasonal Task Suggestions", isOn: $showSeasonalSection)
                    Text("Show a dashboard card suggesting tasks for the current season.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Household Tab

    private var householdTab: some View {
        Form {
            Section("You") {
                playerNameField
            }

            Section("Current") {
                LabeledContent("Active Household", value: dataStore.activeHousehold.name)
            }

            Section("Members") {
                NavigationLink {
                    HouseholdView()
                } label: {
                    Label("Members & Leaderboard", systemImage: "person.3.fill")
                }
            }

            if storeManager.isPro {
                Section("Your Households") {
                    NavigationLink {
                        HouseholdListView()
                    } label: {
                        Label {
                            HStack {
                                Text("Manage Households")
                                Spacer()
                                Text("\(dataStore.listHouseholds().count)")
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "house.lodge.fill")
                        }
                    }
                }
            } else {
                Section("Multiple Households") {
                    ProPromptCard(title: "Manage Multiple Households", icon: "house.lodge.fill")
                    Button { showProUpgrade = true } label: {
                        Label("Unlock with Pro", systemImage: "crown.fill")
                            .foregroundStyle(Theme.xpGold)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Pro Tab

    private var proTab: some View {
        Form {
            if storeManager.isPro {
                Section("Pro Membership") {
                    Label("You're a Pro member!", systemImage: "crown.fill")
                        .foregroundStyle(Theme.xpGold)
                }

            } else {
                Section {
                    Button { showProUpgrade = true } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "crown.fill")
                                .font(.title2)
                                .foregroundStyle(Theme.xpGold)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Upgrade to Pro")
                                    .font(.headline)
                                Text("One-time purchase \u{2014} unlock all features")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)

                    redeemCodeRow

                    Button {
                        Task { await storeManager.restorePurchases() }
                    } label: {
                        Label("Restore Purchase", systemImage: "arrow.clockwise")
                    }
                }

                Section("Backup") {
                    ProPromptCard(title: "Data Export & Import", icon: "square.and.arrow.up")
                }
            }

        }
        .formStyle(.grouped)
    }

    private var playerNameField: some View {
        HStack {
            Text("Your Name")
            Spacer()
            TextField("Your name", text: $editingPlayerName)
                .multilineTextAlignment(.trailing)
                #if os(iOS)
                .textContentType(.givenName)
                .autocorrectionDisabled(true)
                #endif
                .onAppear {
                    if editingPlayerName.isEmpty {
                        editingPlayerName = dataStore.profile.name
                    }
                }
                .onSubmit { commitPlayerName() }
        }
        .onDisappear { commitPlayerName() }
    }

    private func commitPlayerName() {
        let trimmed = editingPlayerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != dataStore.profile.name else { return }
        Task { await dataStore.renameActiveProfile(to: trimmed) }
    }

    @ViewBuilder
    private var redeemCodeRow: some View {
        #if os(iOS)
        Button {
            showRedeemCode = true
        } label: {
            Label("Redeem Promo Code", systemImage: "ticket")
        }
        #else
        Link(destination: URL(string: "macappstore://apps.apple.com/redeem")!) {
            Label("Redeem Promo Code…", systemImage: "ticket")
        }
        #endif
    }

    // MARK: - About Tab

    private var aboutTab: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "clipboard.fill")
                        .font(.system(size: 36))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ADultingHD")
                            .font(.title3.bold())
                        Text("Gamified household task management")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Version \(appVersion) (\(buildNumber))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
            }

            Section("Feedback") {
                #if os(iOS)
                if MFMailComposeViewController.canSendMail() {
                    Button { showingMailComposer = true } label: {
                        Label("Send Feedback", systemImage: "envelope")
                    }
                } else if let url = URL(string: "mailto:\(Self.feedbackEmail)?subject=ADultingHD%20Feedback") {
                    Link(destination: url) {
                        Label("Send Feedback", systemImage: "envelope")
                    }
                }
                #else
                if let url = URL(string: "mailto:\(Self.feedbackEmail)?subject=ADultingHD%20Feedback") {
                    Link(destination: url) {
                        Label("Send Feedback", systemImage: "envelope")
                    }
                }
                #endif
            }

            Section("Tour") {
                Button { showWelcomeTour = true } label: {
                    Label("Show Welcome Tour", systemImage: "sparkles")
                }
                Text("Replay the introduction to see how ADultingHD works.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Legal") {
                Link(destination: Self.privacyURL) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                Link(destination: Self.termsURL) {
                    Label("Terms of Use", systemImage: "doc.text")
                }
            }

            Section("Data") {
                if storeManager.isPro {
                    Button { exportData() } label: {
                        Label(isExporting ? "Preparing Backup…" : "Export Backup", systemImage: "square.and.arrow.up")
                    }
                    .disabled(isExporting)
                    .accessibilityIdentifier("export-backup")
                    Button { showImportPicker = true } label: {
                        Label("Import Backup", systemImage: "square.and.arrow.down")
                    }
                    if let importOutcome {
                        Label(importOutcome.message, systemImage: importOutcome.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(importOutcome.isSuccess ? Theme.successGreen : Theme.warningRed)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Button { showProUpgrade = true } label: {
                        Label("Backup & Restore (Pro)", systemImage: "crown.fill")
                            .foregroundStyle(Theme.xpGold)
                    }
                }
                Button(role: .destructive) {
                    showResetConfirm = true
                } label: {
                    Label("Reset All Data", systemImage: "trash")
                        .foregroundStyle(Theme.warningRed)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Read-only replay: no rename, seeding, sharing, or leaving.
    private var welcomeTourReplay: some View {
        HomeOnboardingTourView(
            playerName: dataStore.profile.name,
            tasks: dataStore.activeTasks,
            onboardingPosition: 1,
            onboardingTotal: 1,
            onComplete: { showWelcomeTour = false },
            isReplay: true
        )
    }

    // MARK: - Helpers

    private func exportData() {
        guard !isExporting else { return }
        isExporting = true
        exportError = nil
        Task {
            defer { isExporting = false }
            guard let data = await dataStore.exportData() else {
                exportError = "Your backup could not be prepared. Try again."
                return
            }
            let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let filename = "ADultingHD-backup-\(timestamp).json"
            do {
                #if os(macOS)
                let panel = NSSavePanel()
                panel.nameFieldStringValue = filename
                panel.allowedContentTypes = [.json]
                if panel.runModal() == .OK, let url = panel.url {
                    try data.write(to: url, options: .atomic)
                }
                #else
                cleanupExport()
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                exportDirectory = directory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent(filename)
                try data.write(to: url, options: .atomic)
                exportFile = BackupExportFile(url: url)
                #endif
            } catch {
                #if os(iOS)
                cleanupExport()
                #endif
                exportError = error.localizedDescription
            }
        }
    }

    #if os(iOS)
    private func cleanupExport() {
        if let exportDirectory { try? FileManager.default.removeItem(at: exportDirectory) }
        exportDirectory = nil
        if let exportCompletionError {
            exportError = exportCompletionError
            self.exportCompletionError = nil
        }
    }
    #endif

    private func handleImport(_ result: Result<URL, Error>) {
        importOutcome = nil
        switch result {
        case .success(let url):
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                importOutcome = .unreadable("The file could not be read.")
                return
            }
            // Decode off the main actor; nothing is written until the user
            // confirms the dialog.
            Task {
                guard let backup = await Task.detached(priority: .userInitiated, operation: { TaskStore.decodeBackup(data) }).value else {
                    importOutcome = .invalidFile
                    return
                }
                pendingImport = PendingImport(backup: backup)
            }
        case .failure(let error):
            importOutcome = .unreadable(error.localizedDescription)
        }
    }

    private func confirmImport(_ pending: PendingImport) {
        pendingImport = nil
        Task {
            await dataStore.importData(pending.backup)
            importOutcome = .success(taskCount: pending.backup.tasks.count)
        }
    }

    private func importConfirmationMessage(_ backup: TaskStore.AppBackup) -> String {
        var message = String(localized: "It contains ^[\(backup.tasks.count) task](inflect: true) and ^[\(backup.completions.count) completion](inflect: true)")
        if let date = backup.exportedAt {
            message += ", saved on \(date.formatted(date: .abbreviated, time: .shortened))"
        }
        message += ". Your current tasks, XP, and completion history will be replaced."
        let household = dataStore.activeHousehold
        if household.isCloudBacked {
            message += " \(household.name) is shared, so its tasks will be replaced for everyone in it."
        }
        return message
    }
}

private struct PendingImport {
    let backup: TaskStore.AppBackup
}

private enum ImportOutcome {
    case success(taskCount: Int)
    case invalidFile
    case unreadable(String)

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .success(let count): String(localized: "Imported ^[\(count) task](inflect: true).")
        case .invalidFile: "That file isn't a valid ADultingHD backup. Nothing was changed."
        case .unreadable(let reason): "Couldn't open the backup: \(reason)"
        }
    }
}

#if os(iOS)
private struct BackupExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

private struct BackupShareSheet: UIViewControllerRepresentable {
    let url: URL
    let onComplete: @MainActor (String?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, error in
            let message = error?.localizedDescription
            Task { @MainActor in onComplete(message) }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif

// MARK: - Manage Tasks View

struct ManageTasksView: View {
    @Environment(DataStore.self) private var dataStore

    var body: some View {
        List {
            Section {
                ForEach(dataStore.tasks.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { task in
                    Toggle(isOn: Binding(
                        get: { task.isActive },
                        set: { _ in Task { await dataStore.toggleTask(task) } }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.name).font(.subheadline)
                            Text("\(task.frequency.rawValue) · \(task.roomDisplayName) · \(task.estimatedMinutes)m")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Manage Tasks")
    }
}
