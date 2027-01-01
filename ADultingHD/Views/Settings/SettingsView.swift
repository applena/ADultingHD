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
    @State private var importReader: Task<Void, Never>?
    @State private var isRestoring = false
    @State private var exportError: String?
    @State private var isExporting = false
    @State private var showProUpgrade = false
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
            Text("This erases your chores, XP, and history from this device, from iCloud, and from your other devices. Households you own are deleted for everyone in them, and you leave any you joined. This can't be undone. If iCloud can't be reached, the reset may stop before deleting anything.")
        }
        .alert("Couldn't reset data", isPresented: Binding(isPresent: $resetError)) {
            Button("OK", role: .cancel) { resetError = nil }
        } message: {
            Text(resetError ?? "The shared household could not be cleaned up.")
        }
        .fileImporter(isPresented: $showImportPicker, allowedContentTypes: [.json]) { result in
            handleImport(result)
        }
        .onDisappear { cancelImportRead() }
        .confirmationDialog(
            "Replace your data with this backup?",
            isPresented: Binding(isPresent: $pendingImport),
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
            Text(importConfirmationMessage(pending))
        }
        .alert("Couldn't export backup", isPresented: Binding(isPresent: $exportError)) {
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
                    .disabled(LaunchArgument.usesFixture)
                    Text("After you allow notifications, you can turn on Daily Reminder, Task Due Alerts, Streak Protection, or Household Activity.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("iCloud Sync") {
                HStack(spacing: 10) {
                    Image(systemName: ICloudMonitor.shared.isICloud ? "icloud.fill" : "icloud.slash")
                        .foregroundStyle(ICloudMonitor.shared.isICloud ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ICloudMonitor.shared.isICloud ? "Syncing across devices" : "To sync, sign in to iCloud and turn on iCloud Drive for ADultingHD.")
                            .font(.subheadline)
                        if isSyncing {
                            Text("Syncing…").font(.caption).foregroundStyle(.secondary)
                        } else if let problem = dataStore.activeSyncProblemMessage {
                            Text(problem)
                                .font(.caption)
                                .foregroundStyle(Theme.warningRed)
                                .fixedSize(horizontal: false, vertical: true)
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

            dataSection

            if storeManager.unlocks(.seasonal) {
                Section("Task Management") {
                    Toggle("Seasonal Task Suggestions", isOn: $showSeasonalSection)
                    Text("Show a dashboard card suggesting tasks for the current season.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Backup, restore, and reset live together in one place.
    private var dataSection: some View {
        Section("Data") {
            if storeManager.unlocks(.backup) {
                Button { exportData() } label: {
                    Label(isExporting ? "Preparing Backup…" : "Export Backup", systemImage: "square.and.arrow.up")
                }
                .disabled(isExporting)
                .accessibilityIdentifier("export-backup")
                if importReader != nil {
                    Button("Cancel Reading Backup", role: .cancel) { cancelImportRead() }
                } else {
                    Button {
                        importOutcome = nil
                        showImportPicker = true
                    } label: {
                        Label(isRestoring ? "Restoring Backup…" : "Import Backup", systemImage: "square.and.arrow.down")
                    }
                    .disabled(isRestoring)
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

    // MARK: - Household Tab

    private var householdTab: some View {
        Form {
            Section("You") {
                playerNameField
            }

            Section {
                NavigationLink {
                    HouseholdScreen()
                } label: {
                    LabeledContent {
                        Text(dataStore.activeHousehold.name)
                    } label: {
                        Label("Household & Members", systemImage: "house.lodge.fill")
                    }
                }
            } footer: {
                Text("Invite people, rename, leave, or switch households.")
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
                    .disabled(storeManager.isPurchasing)
                    if let message = storeManager.purchaseState.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(storeManager.purchaseState.isError ? Theme.warningRed : .secondary)
                    }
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


            Section("Legal") {
                Link(destination: Self.privacyURL) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
                Link(destination: Self.termsURL) {
                    Label("Terms of Use", systemImage: "doc.text")
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Helpers

    private func exportData() {
        guard !isExporting else { return }
        isExporting = true
        exportError = nil
        Task {
            defer { isExporting = false }
            guard let data = await dataStore.exportData() else {
                exportError = "Your backup couldn’t be prepared because some of a home’s data can’t be read on this device. If iCloud is still downloading, wait for it to finish. Otherwise open each home once, then try again."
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

    private func cancelImportRead() {
        importReader?.cancel()
        importReader = nil
    }

    private func handleImport(_ result: Result<URL, Error>) {
        cancelImportRead()
        let destination = dataStore.activeHousehold
        importReader = Task {
            // A cancelled file provider may finish after a newer selection.
            defer { if !Task.isCancelled { importReader = nil } }
            do {
                let url = try result.get()
                let decoded = try await TaskStore.readBackup(from: url)
                try Task.checkCancellation()
                guard let backup = decoded else {
                    throw BackupImportError.invalidFile
                }
                pendingImport = PendingImport(
                    backup: backup, destination: destination, addedHomes: dataStore.homesAdded(by: backup)
                )
            } catch {
                guard !Task.isCancelled, !(error is CancellationError),
                      (error as? CocoaError)?.code != .userCancelled,
                      (error as? URLError)?.code != .cancelled else { return }
                importOutcome = .failure(error.localizedDescription)
            }
        }
    }

    private func confirmImport(_ pending: PendingImport) {
        pendingImport = nil
        isRestoring = true
        Task {
            defer { isRestoring = false }
            do {
                try await dataStore.importData(
                    pending.backup, into: pending.destination, adding: pending.addedHomes.map(\.id)
                )
                importOutcome = .success(taskCount: pending.backup.tasks.count)
            } catch {
                importOutcome = .failure(error.localizedDescription)
            }
        }
    }

    private func importConfirmationMessage(_ pending: PendingImport) -> String {
        let backup = pending.backup
        let household = pending.destination
        var message = String(localized: "It contains ^[\(backup.tasks.count) task](inflect: true) and ^[\(backup.completions.count) completion](inflect: true)")
        if let date = backup.exportedAt {
            message += ", saved on \(date.formatted(date: .abbreviated, time: .shortened))"
        }
        message += ". This replaces the tasks in “\(household.name)” and your profile, XP, and completion history across all households."
        if !pending.addedHomes.isEmpty {
            message += " It also adds \(pending.addedHomes.map { "“\($0.name)”" }.formatted(.list(type: .and)))."
        }
        if household.isCloudBacked {
            message += " Changes to shared tasks affect everyone in this household."
        }
        return message
    }
}

private struct PendingImport {
    let backup: TaskStore.AppBackup
    let destination: Household
    let addedHomes: [TaskStore.HouseholdBackup]
}

private enum ImportOutcome {
    case success(taskCount: Int)
    case failure(String)

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .success(let count): String(localized: "Imported ^[\(count) task](inflect: true).")
        case .failure(let reason): reason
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

