import Foundation
import SwiftUI
import WidgetKit
import CloudKit
import os
#if os(iOS)
import UIKit
#endif

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "DataStore")

enum IncomingHouseholdShareError: LocalizedError {
    case missingPendingShare
    case sharingUnavailable
    case mergeSourceUnavailable
    case mergeDestinationUnavailable
    case invitationBusy
    case awaitingHouseholdIndex

    var errorDescription: String? {
        switch self {
        case .missingPendingShare:
            "That household invite is no longer available. Open the invite link again."
        case .sharingUnavailable:
            "Household sharing is not available in this build."
        case .mergeSourceUnavailable:
            "That home is no longer available to merge. Choose another home or add the invited home separately."
        case .mergeDestinationUnavailable:
            "That shared home is no longer available. Choose a household you have joined."
        case .invitationBusy:
            "This invitation is already being processed."
        case .awaitingHouseholdIndex:
            "iCloud is still checking for your households. Try joining again when your households finish loading."
        }
    }
}

@Observable
@MainActor
final class DataStore {
    var tasks: [HouseholdTask] = [] { didSet { derivedCache = nil } }
    var profile: UserProfile = UserProfile()
    var completions: [TaskCompletion] = []
    var supplyStock: [String: SupplyStock] = [:]
    var isLoaded = false
    private(set) var isWaitingForICloudIndex = false
    /// What the open workspace still lacks from iCloud. Until it arrives, the
    /// profile may be a stand-in, kept out of homes and CloudKit, and an
    /// empty home may not be empty.
    private(set) var missingCloudData = TaskStore.MissingCloudData()

    /// Multi-household index. After `load()` always contains at least one
    /// household with a valid `activeHouseholdId`. Mutated only via household
    /// management methods — kept `private(set)` so views can't bypass save/sync.
    private(set) var householdIndex: HouseholdIndex = HouseholdIndex(
        households: [],
        activeHouseholdId: UUID(),
        schemaVersion: HouseholdIndex.currentSchemaVersion
    )

    /// Pending celebrations, shown one at a time in order.
    var celebrationQueue: [Celebration] = []
    var currentCelebration: Celebration? { celebrationQueue.first }

    func dismissCelebration(_ id: Celebration.ID) {
        celebrationQueue.removeAll { $0.id == id }
    }

    var householdActivityFeed: [HouseholdActivity] = []

    /// Set after joining a shared household when the current profile's display
    /// name collides with an existing member's name. The UI presents a sheet
    /// to prompt for a unique name before leaderboards become ambiguous.
    var pendingNameClash: NameClash?

    /// One atomic value for the share a first-time user is considering. The
    /// metadata remains file-private so views can display context but cannot
    /// accidentally accept the share outside DataStore's lifecycle methods.
    var pendingOnboardingShare: PendingOnboardingShare? { invitations.onboardingShare }

    struct PendingHouseholdInvitation: Identifiable {
        let id: String
        let householdName: String
        let inviterName: String?
        let existingHouseholdID: UUID?
        let info: HouseholdShareInfo
        let accept: @MainActor () async throws -> HouseholdShareInfo
    }

    let invitations = HouseholdInvitationCoordinator<PendingHouseholdInvitation, PendingOnboardingShare>()
    var pendingHouseholdInvitation: PendingHouseholdInvitation? { invitations.pending }
    var isJoiningHousehold: Bool { invitations.isJoining }
    var invitationLinkError: HouseholdShareDiagnostic? {
        get { invitations.linkError }
        set { invitations.linkError = newValue }
    }
    enum CloudSyncProblem: Equatable {
        case iCloudUnavailable, unreachable, unsentChanges

        var message: String {
            switch self {
            case .iCloudUnavailable: "iCloud isn’t available, so shared homes aren’t syncing. Check that you’re signed in to iCloud."
            case .unreachable: "Couldn’t reach iCloud. Shared changes will sync when you’re back online."
            case .unsentChanges: "Some changes haven’t reached your household yet. They’ll retry automatically."
            }
        }
    }

    /// Why each shared household isn't syncing right now. That household's
    /// next successful pull, or a push with no failures, clears it.
    var cloudSyncProblems: [UUID: CloudSyncProblem] = [:]
    /// Joined households whose zone this device can no longer reach. Kept in
    /// memory only; the next pull finds out again.
    var lostAccessHouseholdIDs: Set<UUID> = []

    var activeHouseholdLostAccess: Bool { lostAccessHouseholdIDs.contains(activeHouseholdId) }

    /// What to tell the user about the active shared household's sync, if
    /// anything.
    var activeSyncProblemMessage: String? {
        guard activeHousehold.isCloudBacked else { return nil }
        if activeHouseholdLostAccess {
            return "You no longer have access to this shared home. Its owner stopped sharing it or removed you. Keep a private copy, or remove it."
        }
        return cloudSyncProblems[activeHouseholdId]?.message
    }
    let invitationClient: HouseholdInvitationClient

    struct PendingOnboardingShare: Identifiable {
        let id: String
        let householdName: String
        let inviterName: String?
        let bootstrapHouseholdID: UUID?
        let metadata: CKShare.Metadata
    }

    struct NameClash: Identifiable, Equatable {
        let id = UUID()
        let householdName: String
        let existingNames: [String]
        let currentName: String
    }


    let store: TaskStore
    let householdWorkspaceStore: HouseholdWorkspaceStore
    let ckSync: CloudKitSync
    let cloudSync: HouseholdSyncCoordinator

    /// The app's preferences. Tests pass a scratch suite so they never read
    /// or change the developer's real settings.
    let defaults: UserDefaults
    /// Where the widget's summary is written; nil skips it.
    private let widgetDefaults: UserDefaults?
    private let reloadWidgetTimelines: @MainActor () -> Void
    private let waitForICloudIndexPoll: @MainActor () async throws -> Void

    init(
        store: TaskStore = TaskStore(),
        invitationClient: HouseholdInvitationClient = .live,
        defaults: UserDefaults = .standard,
        widgetDefaults: UserDefaults? = ProcessInfo.processInfo.isRunningUnitTests ? nil : SharedDefaults.appGroup,
        reloadWidgetTimelines: @escaping @MainActor () -> Void = { WidgetCenter.shared.reloadAllTimelines() },
        ckSync: CloudKitSync = .shared,
        waitForICloudIndexPoll: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(400))
        }
    ) {
        self.store = store
        self.ckSync = ckSync
        self.invitationClient = invitationClient
        self.defaults = defaults
        self.widgetDefaults = widgetDefaults
        self.reloadWidgetTimelines = reloadWidgetTimelines
        self.waitForICloudIndexPoll = waitForICloudIndexPoll
        householdWorkspaceStore = HouseholdWorkspaceStore(store: store)
        cloudSync = HouseholdSyncCoordinator(ckSync: ckSync, store: store)
        reloads.rerun = { [weak self] kind in
            switch kind {
            case .local: await self?.load()
            case .cloudKit: await self?.pullFromCloudKit()
            }
        }
        cloudSync.onPushFinished = { [weak self] id, failed in
            self?.cloudPushFinished(for: id, failed: failed)
        }
    }

    @ObservationIgnored
    var notificationManager: NotificationManager?
    /// Whether this player may unlock every achievement, not just the free
    /// ones. The app wires it to the store; tests default to Pro.
    @ObservationIgnored
    var unlocksAllAchievements: @MainActor () -> Bool = { true }
    /// Removed households this launch has finished erasing.
    @ObservationIgnored
    var erasedHouseholdIDs: Set<UUID> = []
    @ObservationIgnored
    private var syncObserverTokens: [NSObjectProtocol] = []
    /// Runs one `load()` or `pullFromCloudKit()` at a time and collapses
    /// bursts of them into a single follow-up.
    @ObservationIgnored
    let reloads = ReloadCoalescer()
    /// The push-driven pull that hasn't started yet, shared by pushes that
    /// arrive while it waits.
    @ObservationIgnored
    var queuedRemoteChangePull: Task<RemoteCloudKitChangeResult, Never>?

    /// Today's start-of-day, tracked as `@Observable` state so `dueTasks`/
    /// `overdueTasks` re-evaluate when the calendar day rolls over while the
    /// app is foregrounded — SwiftUI has no other reason to re-render those
    /// views, since nothing about `tasks` itself changed. Advanced only by
    /// `refreshForCurrentDay()`.
    private(set) var currentDay: Date = Calendar.current.startOfDay(for: Date()) { didSet { derivedCache = nil } }

    @ObservationIgnored private var derivedCache: DerivedTaskState?

    /// Schedules derived from `tasks` as of `currentDay`, rebuilt only when
    /// either changes. Reading it observes both.
    var derivedTaskState: DerivedTaskState {
        let tasks = tasks, day = currentDay
        if let derivedCache { return derivedCache }
        let state = DerivedTaskState(tasks: tasks, day: day)
        derivedCache = state
        return state
    }

    @ObservationIgnored
    private var dayRolloverObserverTokens: [NSObjectProtocol] = []
    /// The user has opted into sharing on this device. The `CKContainer`
    /// trap on unsigned builds is guarded in `CloudKitSync.runtimeSupportsCloudKit`.
    var isHouseholdSharingEnabled: Bool {
        defaults.bool(forKey: PrefKey.householdSharingEnabled)
    }

    func configure(notificationManager: NotificationManager) {
        self.notificationManager = notificationManager
        notificationManager.reminderTasks = { [weak self] in
            guard let self, self.isLoaded else { return nil }
            return self.tasks
        }
        if isLoaded { notificationManager.reconcileTaskReminders() }
    }

    // MARK: - Derived State

    var activeTasks: [HouseholdTask] { derivedTaskState.active }

    /// Active tasks due on or before `currentDay`, longest-missed first.
    var dueTasks: [HouseholdTask] { derivedTaskState.due }

    /// Active tasks with no schedule that haven't been done yet. Shown on
    /// Home so a name-only task is visible, but never counted as due.
    var anytimeTasks: [HouseholdTask] {
        tasks.filter(\.isAnytime).sorted { $0.createdAt > $1.createdAt }
    }

    /// The subset of `dueTasks` whose occurrence has actually passed —
    /// carried-forward misses, not merely due today. Surfaced in the task
    /// list, Schedule, and dashboard so carry-forward is visible, not just
    /// a silent sort-order nudge.
    var overdueTasks: [HouseholdTask] { derivedTaskState.overdue }

    /// Due state for a task row, on the same day the lists use.
    func dueStatus(of task: HouseholdTask) -> (isDue: Bool, isOverdue: Bool, daysOverdue: Int) {
        derivedTaskState.status(of: task)
    }

    /// Every member's completions in the active household (legacy
    /// completions without a household count when their task is here).
    var activeHouseholdCompletions: [TaskCompletion] {
        let taskIDs = Set(tasks.map(\.id))
        return completions.filter { isInActiveHousehold($0, taskIDs: taskIDs) }
    }

    /// Same set as `activeHouseholdCompletions`, limited to today. The day
    /// range is checked first because it is the cheapest test.
    var todayCompletions: [TaskCompletion] {
        completions(onDayOf: Date())
    }

    func completions(onDayOf day: Date, calendar: Calendar = .current) -> [TaskCompletion] {
        guard let interval = calendar.dateInterval(of: .day, for: day) else { return [] }
        let taskIDs = Set(tasks.map(\.id))
        return completions.filter {
            $0.completedAt >= interval.start && $0.completedAt < interval.end
                && isInActiveHousehold($0, taskIDs: taskIDs)
        }
    }

    private func isInActiveHousehold(_ completion: TaskCompletion, taskIDs: Set<UUID>) -> Bool {
        completion.householdId == activeHouseholdId
            || (completion.householdId == nil && taskIDs.contains(completion.taskId))
    }

    /// This user's own completions; achievements and their progress bars
    /// read these, never a housemate's.
    var personalCompletions: [TaskCompletion] {
        completions.filter { $0.isBy(profile.id) }
    }

    func canUndoCompletion(_ completion: TaskCompletion) -> Bool {
        completion.isBy(profile.id)
            && (completion.householdId == nil || completion.householdId == activeHouseholdId)
            && Calendar.current.isDateInToday(completion.completedAt)
    }

    /// Unknown legacy provenance stays local unless migration can attribute it
    /// to exactly one workspace. Catalog task IDs alone are not ownership.
    /// Personal completions never leave the user's devices.
    static func completionsForSharing(
        _ completions: [TaskCompletion],
        householdID: UUID,
        authoredBy profileID: UUID? = nil
    ) -> [TaskCompletion] {
        completions.filter { completion in
            completion.householdId == householdID
                && !completion.isPersonal
                && (profileID.map { completion.isBy($0) } ?? true)
        }
    }

    /// Optional spatial organization for screens that explicitly opt into a
    /// room view. Task-first screens should use `tasks` directly.
    var tasksByRoom: [String: [HouseholdTask]] {
        Dictionary(uniqueKeysWithValues: HouseholdTask.groupedByRoom(tasks, room: \.room))
    }

    var allSupplies: [String: [HouseholdTask]] {
        var result: [String: [HouseholdTask]] = [:]
        for task in activeTasks {
            for supply in task.supplies {
                result[supply, default: []].append(task)
            }
        }
        return result
    }

    // MARK: - Household Index Convenience

    /// The write path for `householdIndex` from DataStore's extension files.
    /// Views must not call it: they would bypass save and sync.
    func editHouseholdIndex<Result>(_ body: (inout HouseholdIndex) throws -> Result) rethrows -> Result {
        try body(&householdIndex)
    }

    /// The UUID of the currently active household. Always valid after `load()`.
    var activeHouseholdId: UUID { householdIndex.activeHouseholdId }

    /// The currently active household, or a synthesized fallback if the index
    /// is empty (only possible during migration or after reset).
    var activeHousehold: Household {
        householdIndex.activeHousehold
            ?? Household.newLocal(id: householdIndex.activeHouseholdId, name: Household.defaultName, members: [])
    }

    /// People in the active household now; former members are left out.
    var householdProfiles: [UserProfile] {
        activeHousehold.currentMembers
    }

    /// Whether the active household has more than one member — the single
    /// source of truth for gating assignee pickers/filters, since solo
    /// households have only one possible assignee.
    var hasMultipleAssignees: Bool { householdProfiles.count > 1 }

    /// Who recorded a completion. Legacy completions without a profile are
    /// the device user's own.
    func completer(of completion: TaskCompletion) -> UserProfile? {
        member(id: completion.profileId ?? profile.id)
    }

    /// The device user or a household member with this id.
    func member(id: UUID?) -> UserProfile? {
        guard let id else { return nil }
        return id == profile.id ? profile : activeHousehold.members.first { $0.id == id }
    }

    /// "You" for the device user, otherwise the member's name.
    func displayName(of member: UserProfile) -> String {
        member.id == profile.id ? "You" : member.name
    }

    /// Shared completion history belonging to the active household only.
    var householdContributions: [TaskCompletion] {
        Self.completionsForSharing(completions, householdID: activeHouseholdId)
    }

    /// Current-week task XP, scoped to shared household contributions.
    var weeklyLeaderboard: [WeeklyXPEntry] {
        WeeklyLeaderboard.entries(members: householdProfiles, completions: householdContributions)
    }

    // MARK: - Load

    func load() async {
        await reloads.run(.local) {
            await householdWorkspaceStore.withSerializedAccess {
                await loadSerializedWorkspace()
            }
        }
    }

    /// Runs a change to the workspace under the lock, on top of whatever the
    /// user's other devices have saved to iCloud so far. Saves write whole
    /// files from memory, so a change made on an older copy would erase
    /// theirs. Every user action that saves goes through here.
    func withCurrentWorkspace<Result>(
        _ operation: @MainActor () async throws -> Result
    ) async rethrows -> Result {
        try await householdWorkspaceStore.withSerializedAccess {
            await loadCloudChangesWhileSerialized()
            return try await operation()
        }
    }

    /// Reloads if iCloud holds a copy this device hasn't loaded, and returns
    /// whether it did. Anything looked up before, including the active
    /// household, may have changed then. An operation that waits on the
    /// network while it holds the lock calls this again before it saves.
    @discardableResult
    func loadCloudChangesWhileSerialized() async -> Bool {
        guard await store.claimUnloadedCloudChanges(
            active: activeHouseholdId, mirrors: householdIndex.taskMirrors
        ) else { return false }
        logger.info("☁️ loading newer iCloud files before a change")
        await loadSerializedWorkspace()
        return true
    }

    /// Saves the index after a home starts or stops being shared. Its records
    /// then belong in different iCloud files (`TaskMirror`). Any already
    /// there predate the change, so they are no reason to reload.
    ///
    /// Once sharing ends, iCloud must hold everything CloudKit carried. That
    /// is saved before the index, so no other device sees the home as
    /// unshared while its files are missing or old. `hadSharedRecords` is
    /// `HouseholdSyncCoordinator.hasReceivedZone` from before the home's sync
    /// state was reset: without them this device has only part of the home,
    /// which must not replace another device's full copy.
    func saveSharingChangeWhileSerialized(of householdID: UUID, hadSharedRecords: Bool = false) async {
        let mirror = householdIndex.taskMirror(for: householdID)
        if mirror == .all, hadSharedRecords {
            await store.saveFullCopy(
                of: householdID,
                open: householdID == activeHouseholdId ? (tasks, supplyStock) : nil,
                completions: completions
            )
        }
        await store.saveHouseholdIndex(householdIndex)
        await store.disregardUnreadCloudFiles(of: householdID, mirror: mirror)
    }

    private func loadSerializedWorkspace(appliesPendingProfileRemovals: Bool = true) async {
        defer { notificationManager?.reconcileTaskReminders() }
        #if DEBUG
        if LaunchArgument.demo {
            // `-onboarding` walks setup from a first launch's empty workspace.
            let demo = LaunchArgument.onboarding
                ? DemoData.firstLaunch() : DemoData.generate()
            householdIndex = HouseholdIndex(
                households: [demo.household],
                activeHouseholdId: demo.household.id,
                schemaVersion: HouseholdIndex.currentSchemaVersion
            )
            tasks = demo.tasks
            profile = demo.profile
            completions = demo.completions
            supplyStock = demo.supplyStock
            refreshStreakState()
            isLoaded = true
            logger.info("🎬 Demo data loaded")
            return
        }
        #endif

        // Run the one-time layout migration before any reads so subsequent
        // scoped loads see the new directory structure.
        await migrateToHouseholdsLayoutIfNeeded()

        // Snapshot household state before reload for change detection on subsequent loads
        let wasLoaded = isLoaded
        let previousHouseholdID = activeHouseholdId
        let activityBefore = wasLoaded ? activitySnapshot : nil

        // Resolve the complete workspace into locals first. Publishing the
        // index before its scoped files finish loading would briefly pair the
        // new active household with the previous household's tasks/stock.
        var loadedIndex: HouseholdIndex
        if var savedIndex = await store.loadHouseholdIndex() {
            if savedIndex.schemaVersion != HouseholdIndex.currentSchemaVersion {
                savedIndex.schemaVersion = HouseholdIndex.currentSchemaVersion
                await store.saveHouseholdIndex(savedIndex)
            }
            loadedIndex = savedIndex
            // The index can arrive well before the files it lists.
            if !isLoaded, await isFirstDownloadPending(for: savedIndex) {
                loadedIndex = await waitForSyncedWorkspace(savedIndex) ?? savedIndex
            }
        } else if householdIndex.households.isEmpty {
            // A fresh install may see iCloud placeholders before the user's
            // synced index downloads. Wait briefly for it rather than writing
            // a bootstrap that could replace it.
            if await store.cloudMayHoldUndownloadedIndex(), let synced = await waitForSyncedWorkspace() {
                loadedIndex = synced
            } else {
                // The profile loaded below may already exist in iCloud.
                // Don't add the in-memory placeholder as a second member.
                loadedIndex = makeFreshDefaultIndex(members: [])
                await store.saveBootstrapHouseholdIndex(loadedIndex)
            }
        } else {
            loadedIndex = householdIndex
        }
        rememberMigratedHousehold(in: loadedIndex)
        await eraseHouseholdsRemovedElsewhere(in: loadedIndex)

        let activeId = loadedIndex.activeHouseholdId
        let mirrors = loadedIndex.taskMirrors
        let activeMirror = mirrors[activeId] ?? .all
        // First: what the stand-in for a late profile recorded becomes the
        // user's own as it loads.
        var resolvedProfile = await store.loadProfile()
        async let loadedTasks = store.loadTasks(for: activeId, mirror: activeMirror)
        async let loadedCompletions = store.loadCompletions(mirrors: mirrors)

        var (resolvedTasks, resolvedCompletions) = await (loadedTasks, loadedCompletions)
        // A device on an older build can write a removed household's history
        // back into the global file.
        let erasedIDs = loadedIndex.householdIDsToErase
        if resolvedCompletions.contains(where: { $0.householdId.map(erasedIDs.contains) ?? false }) {
            Self.eraseHistory(of: erasedIDs, from: &resolvedCompletions, keepingActiveDaysIn: &resolvedProfile)
            await store.saveProfile(resolvedProfile)
            await store.saveCompletions(resolvedCompletions, mirrors: mirrors)
        }
        let resolvedStock = await store.loadSupplyStock(
            for: activeId,
            mirror: activeMirror,
            sharedSupplies: Self.sharedSupplyNames(in: resolvedTasks)
        )
        let missing = await store.missingCloudData(for: activeId, mirror: activeMirror)
        let loadedWorkspace = (resolvedTasks, resolvedProfile, resolvedCompletions, resolvedStock)
        var scopedCompletions = loadedWorkspace.2
        if scopedCompletions.contains(where: { $0.householdId == nil }) {
            var ownersByTaskID: [UUID: Set<UUID>] = [:]
            for home in loadedIndex.households {
                let homeTasks = home.id == activeId ? loadedWorkspace.0 : await store.loadTasks(for: home.id, mirror: home.taskMirror)
                for task in homeTasks { ownersByTaskID[task.id, default: []].insert(home.id) }
            }
            let attributed = Self.attributingLegacyCompletions(scopedCompletions, ownersByTaskID: ownersByTaskID)
            // Un-attributable completions stay nil. Skipping the save when
            // nothing changed avoids re-encoding the whole history on every
            // launch and reload (TaskStore would then skip the write itself).
            if !attributed.elementsEqual(scopedCompletions, by: { $0.householdId == $1.householdId }) {
                scopedCompletions = attributed
                await store.saveCompletions(scopedCompletions, mirrors: mirrors)
            }
        }
        var finalIndex = loadedIndex
        var indexNeedsSave = false
        if !missing.profile, let householdPosition = finalIndex.households.firstIndex(where: { $0.id == activeId }) {
            let loadedProfile = loadedWorkspace.1
            if finalIndex.households[householdPosition].upsertMember(loadedProfile) {
                indexNeedsSave = true
            }
        }
        // A task's privacy lives on the task and its completions. Older
        // builds kept it in id sets in the index: mark those tasks'
        // completions once, then drop the sets.
        let legacyPrivateTaskIDs = finalIndex.legacyPrivateTaskIDs
        let marked = TaskCompletion.markingPersonal(
            TaskCompletion.markingPersonal(scopedCompletions, taskIDs: legacyPrivateTaskIDs),
            taskIDs: Set(loadedWorkspace.0.filter(\.isPersonal).map(\.id)), in: activeId
        )
        if !marked.elementsEqual(scopedCompletions, by: { $0.isPersonal == $1.isPersonal }) {
            scopedCompletions = marked
            await store.saveCompletions(scopedCompletions, mirrors: mirrors)
        }
        if !legacyPrivateTaskIDs.isEmpty {
            finalIndex.dropLegacyPrivateTaskIDs()
            indexNeedsSave = true
        }
        let pendingRemovedProfileIDs = appliesPendingProfileRemovals ? await store.loadPendingRemovedProfileIDs() : []
        if !pendingRemovedProfileIDs.isEmpty {
            let toRemove = pendingRemovedProfileIDs.subtracting([loadedWorkspace.1.id])
            let hadObsoleteMember = !toRemove.isEmpty && finalIndex.households.contains {
                !$0.isCloudBacked && $0.members.contains { toRemove.contains($0.id) }
            }
            if hadObsoleteMember {
                finalIndex = Self.replacingPreviousMembers(
                    in: finalIndex,
                    removing: pendingRemovedProfileIDs,
                    with: loadedWorkspace.1
                )
                indexNeedsSave = true
            }
        }
        if indexNeedsSave {
            let indexSaved = await store.saveHouseholdIndex(finalIndex)
            if indexSaved, !pendingRemovedProfileIDs.isEmpty {
                await store.savePendingRemovedProfileIDs([])
            }
        } else if !pendingRemovedProfileIDs.isEmpty {
            await store.savePendingRemovedProfileIDs([])
        }

        // Load the active shared household's persisted sync baseline before
        // publishing `isLoaded` so the first save after launch diffs against it.
        if finalIndex.households.first(where: { $0.id == activeId })?.isCloudBacked == true {
            _ = await cloudSync.syncState(for: activeId)
        }

        // One synchronous publication boundary: SwiftUI never observes a
        // household index paired with another household's workspace.
        householdIndex = finalIndex
        tasks = loadedWorkspace.0
        profile = loadedWorkspace.1
        completions = scopedCompletions
        supplyStock = loadedWorkspace.3
        missingCloudData = missing
        let today = Calendar.current.startOfDay(for: Date())
        if today != currentDay { currentDay = today }
        refreshStreakState()
        isLoaded = true
        updateWidgetData()
        logger.info("DataStore loaded: \(self.tasks.count) tasks, level \(self.profile.level), household '\(self.activeHousehold.name, privacy: .private)'")

        if let activityBefore, previousHouseholdID == activeHouseholdId {
            detectHouseholdChanges(since: activityBefore)
        }

        await unlockEarnedAchievementsWhileSerialized()

        // The app resumes CloudKit after this local publication so startup is
        // useful offline. CloudKitSync.setup validates runtime availability.
    }

    static func attributingLegacyCompletions(
        _ completions: [TaskCompletion], ownersByTaskID: [UUID: Set<UUID>]
    ) -> [TaskCompletion] {
        completions.map { completion in
            guard completion.householdId == nil,
                  let owners = ownersByTaskID[completion.taskId], owners.count == 1 else { return completion }
            var scoped = completion
            scoped.householdId = owners.first
            return scoped
        }
    }

    private func makeFreshDefaultIndex(members: [UserProfile]) -> HouseholdIndex {
        let household = Household.newLocal(name: Household.defaultName, members: members, isOnboardingBootstrap: true)
        return HouseholdIndex(
            households: [household],
            activeHouseholdId: household.id,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        )
    }

    // MARK: - Multi-household migration

    /// One-time migration from the legacy flat file layout (tasks.json +
    /// supply_stock.json + household.json at the Documents root) into the new
    /// per-household directory tree. Idempotent; gated on a UserDefaults flag
    /// so it runs at most once per device. Legacy files are left in place so
    /// a crash mid-migration cleanly retries on the next launch.
    private func migrateToHouseholdsLayoutIfNeeded() async {
        let flagKey = PrefKey.householdsLayoutMigratedV2
        if defaults.bool(forKey: flagKey) { return }

        // If another device already migrated and iCloud synced households.json
        // to us, just adopt it without touching local legacy files.
        if var existing = await store.loadHouseholdIndex() {
            existing.schemaVersion = HouseholdIndex.currentSchemaVersion
            await store.saveHouseholdIndex(existing)
            defaults.set(true, forKey: flagKey)
            logger.info("🏠 Adopted migrated HouseholdIndex from iCloud")
            return
        }

        let legacyTasks = await store.loadTasksLegacy()
        let legacyStock = await store.loadSupplyStockLegacy()
        let legacyMembers = await store.loadLegacyHouseholdProfiles()
        // A new install has no flat layout to migrate. Let the normal load
        // wait for the synced index before it creates any default files.
        guard legacyTasks != nil || legacyStock != nil || legacyMembers != nil else {
            defaults.set(true, forKey: flagKey)
            return
        }

        // Old flat files can coexist with an undownloaded index from
        // another device. Even loadProfile() may write a default profile.
        await store.beginCloudReconciliation()

        // Determine a stable default household id. Reuse one we persisted
        // earlier if present, otherwise mint a new one and store it so any
        // retry on the next launch picks the same id.
        let defaultIdString = defaults.string(forKey: PrefKey.defaultHouseholdId) ?? UUID().uuidString
        defaults.set(defaultIdString, forKey: PrefKey.defaultHouseholdId)
        let defaultId = UUID(uuidString: defaultIdString) ?? UUID()

        let householdName = Household.defaultName

        // Load current profile so the device user is always in the household's
        // member list even if legacy household.json didn't include them.
        let currentProfile = await store.loadProfile()
        var members = legacyMembers ?? []
        if !members.contains(where: { $0.id == currentProfile.id }) {
            members.append(currentProfile)
        }

        // Reuse the legacy CloudKit zone name only for this migration so
        // existing TestFlight users don't lose their records. New households
        // must receive a unique zone because CloudKit cannot rename zones.
        let defaultHousehold = Household.newLocal(
            id: defaultId,
            name: householdName,
            members: members,
            zoneName: ZoneName.household
        )

        // Copy (not move) legacy files into the per-household directory. Copy
        // rather than move so a crash mid-migration leaves legacy files intact
        // and next launch retries cleanly.
        if let legacyTasks {
            await store.saveTasks(legacyTasks, for: defaultId, mirror: .all)
        }
        if let legacyStock {
            await store.saveSupplyStock(legacyStock, for: defaultId, mirror: .all)
        }

        let index = HouseholdIndex(
            households: [defaultHousehold],
            activeHouseholdId: defaultId,
            schemaVersion: HouseholdIndex.currentSchemaVersion
        )
        await store.saveHouseholdIndex(index)

        // Single commit point — only flip the flag once the new layout is
        // fully written.
        defaults.set(true, forKey: flagKey)
        logger.info("🏠 Migrated legacy layout into household \(defaultId.uuidString, privacy: .public) '\(householdName, privacy: .private)'")
    }

    /// Call before publishing the workspace `index` opens.
    func refreshMissingCloudData(for index: HouseholdIndex) async {
        let id = index.activeHouseholdId
        missingCloudData = await store.missingCloudData(for: id, mirror: index.taskMirror(for: id))
    }

    private func syncDeviceUser(_ profile: UserProfile, into householdID: UUID) {
        guard !missingCloudData.profile,
              let hIdx = householdIndex.households.firstIndex(where: { $0.id == householdID }) else { return }
        _ = editHouseholdIndex { $0.households[hIdx].upsertMember(profile) }
    }

    func updateWidgetData() {
        guard let widgetDefaults else { return }
        let changed = SharedDefaults.updateWidgetData(
            in: widgetDefaults,
            dueTasks: dueTasks.count,
            streak: profile.currentStreak,
            level: profile.level,
            levelTitle: profile.levelTitle,
            xpProgress: profile.xpProgress,
            totalXP: profile.totalXP,
            todayCompleted: todayCompletions.count,
            nextTaskName: dueTasks.first?.name
        )
        if changed { reloadWidgetTimelines() }
    }

    // MARK: - Persistence

    /// Persist the active workspace while `HouseholdWorkspaceStore` owns the
    /// serialized mutation transaction, so the active id and published state
    /// cannot change between mutation and disk writes.
    ///
    /// Invariant: no code outside `TaskStore` and this method should call
    /// `store.saveProfile(_:)`, so profile mutations always update
    /// `syncDeviceUser`, `householdIndex`, widgets, and CloudKit pushes.
    @discardableResult
    func saveCurrentWorkspaceWhileSerialized(savesProfile: Bool = true, enqueuesCloudPush: Bool = true) async -> Bool {
        let householdID = activeHouseholdId
        if savesProfile { await store.saveProfile(profile) }
        let completionsSaved = await store.saveCompletions(completions, mirrors: householdIndex.taskMirrors)
        guard let household = householdIndex.households.first(where: { $0.id == householdID }) else { return false }

        let tasksSaved = await store.saveTasks(tasks, for: householdID, mirror: household.taskMirror)
        syncDeviceUser(profile, into: householdID)
        let indexSaved = await store.saveHouseholdIndex(householdIndex)
        updateWidgetData()
        if enqueuesCloudPush { enqueueCloudPush(for: householdID) }
        return tasksSaved && completionsSaved && indexSaved
    }

    // MARK: - iCloud Documents Sync

    /// Registers a MainActor-dispatched observer for `name` and appends its
    /// token to `tokens`. Shared by `startSyncObserver()` and
    /// `startDayRolloverObserver()` so each doesn't re-implement the
    /// addObserver + `Task { @MainActor in ... }` + token-bookkeeping
    /// boilerplate.
    private func observe(_ name: Notification.Name, into tokens: inout [NSObjectProtocol], handler: @escaping @MainActor () async -> Void) {
        tokens.append(
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in await handler() }
            }
        )
    }

    /// Ends the startup wait. Startup still uses the reconciled index if it
    /// arrives, or the normal local bootstrap path if it is still missing.
    func startFreshLocally() {
        isWaitingForICloudIndex = false
    }

    private func isFirstDownloadPending(for index: HouseholdIndex) async -> Bool {
        let id = index.activeHouseholdId
        return await store.isFirstDownloadPending(for: id, mirror: index.taskMirror(for: id))
    }

    /// Waits for the synced index, unless it is already here as `index`, and
    /// for the profile and the open home's files. Returns the index if it
    /// arrived, even when the rest didn't.
    private func waitForSyncedWorkspace(_ index: HouseholdIndex? = nil) async -> HouseholdIndex? {
        var index = index
        isWaitingForICloudIndex = true
        defer { isWaitingForICloudIndex = false }
        let deadline = ContinuousClock.now + .seconds(8)
        while isWaitingForICloudIndex && ContinuousClock.now < deadline {
            do {
                try await waitForICloudIndexPoll()
            } catch {
                break
            }
            // Check once more even if Start fresh was tapped during the wait.
            if index == nil { index = await store.loadHouseholdIndex() }
            if let index, await !isFirstDownloadPending(for: index) { return index }
        }
        logger.info("☁️ Startup wait ended before iCloud delivered everything; continuing with what is here")
        return index
    }

    /// Start listening for remote iCloud changes. Safe to call once. CloudKit
    /// pushes arrive through `handleRemoteCloudKitChange()`.
    func startSyncObserver() {
        guard syncObserverTokens.isEmpty else { return }

        observe(.iCloudInitialGatherDidFinish, into: &syncObserverTokens) { [weak self] in
            await self?.store.finishCloudReconciliationIfRemoteEmpty()
        }

        observe(.dataDidSync, into: &syncObserverTokens) { [weak self] in
            await self?.load()
            logger.info("☁️ reloaded from iCloud sync")
        }
    }

    // MARK: - Midnight Rollover

    /// Start listening for the calendar day changing (or the system clock
    /// jumping, e.g. time zone travel) so `refreshForCurrentDay()` runs
    /// while the app is foregrounded, not only on next launch. Safe to call
    /// once.
    func startDayRolloverObserver() {
        guard dayRolloverObserverTokens.isEmpty else { return }
        for name in [Notification.Name.NSCalendarDayChanged, Notification.Name.NSSystemClockDidChange] {
            observe(name, into: &dayRolloverObserverTokens) { [weak self] in await self?.refreshForCurrentDay() }
        }
        #if os(iOS)
        observe(UIApplication.significantTimeChangeNotification, into: &dayRolloverObserverTokens) { [weak self] in await self?.refreshForCurrentDay() }
        #endif
    }

    /// Re-anchors `currentDay` to today. A no-op if the calendar day hasn't
    /// actually changed. Otherwise recomputes derived due/overdue state
    /// (via the `currentDay` observable), refreshes the widget's snapshot so
    /// its due count updates without requiring an app launch, and
    /// reschedules pending local task reminders against each task's current
    /// occurrence. Call on `scenePhase` becoming `.active` in addition to
    /// the notification-driven path in `startDayRolloverObserver()`, so a
    /// resume-from-background catches a rollover that happened while
    /// suspended.
    func refreshForCurrentDay() async {
        await householdWorkspaceStore.withSerializedAccess {
            let today = Calendar.current.startOfDay(for: Date())
            guard today != currentDay else { return }
            currentDay = today
            // A streak can die at this midnight boundary — recompute it (and
            // re-plan the streak-at-risk warning) rather than showing
            // yesterday's flame count until the next full load().
            refreshStreakState()
            updateWidgetData()
            notificationManager?.reconcileTaskReminders()
            logger.info("🌅 Rolled over to new day, recomputed due/overdue state")
        }
    }

    // MARK: - Export/Import

    func exportData() async -> Data? {
        await householdWorkspaceStore.withSerializedAccess {
            await store.exportBackup(
                householdId: activeHouseholdId, mirrors: householdIndex.taskMirrors,
                households: householdIndex.households
            )
        }
    }

    private func homePlan(for backup: TaskStore.AppBackup) -> BackupHomePlan {
        BackupHomePlan(
            backup.otherHouseholds ?? [], open: backup.householdId,
            listed: Set(householdIndex.households.map(\.id)),
            removed: householdIndex.removedHouseholdIDs
        )
    }

    /// The homes importing `backup` would add to this device.
    func homesAdded(by backup: TaskStore.AppBackup) -> [TaskStore.HouseholdBackup] {
        homePlan(for: backup).added
    }

    /// The index after a restore, or nil when the restore doesn't change it:
    /// the backup's missing homes are listed, and a first-launch home standing
    /// in for one that is gone takes its name.
    private func restoringHomes(
        _ homes: BackupHomePlan, of backup: TaskStore.AppBackup, into destination: Household
    ) -> HouseholdIndex? {
        var index = householdIndex
        var renamed = false
        if let name = backup.householdName, !name.isEmpty, let source = backup.householdId,
           !index.households.contains(where: { $0.id == source }),
           destination.isOnboardingBootstrap, destination.ownerIsCurrentUser, !destination.isCloudBacked {
            index = HouseholdWorkspaceStore.renaming(destination.id, to: name, in: index) ?? index
            renamed = true
        }
        let member = backup.profile.sanitized()
        index.households += homes.added.map {
            Household.newLocal(id: $0.id, name: $0.name.isEmpty ? Household.defaultName : $0.name, members: [member])
        }
        return renamed || !homes.added.isEmpty ? index : nil
    }

    /// Recheck the destination and sharing warning the user saw after any
    /// queued household transitions, then publish before releasing the workspace.
    /// `confirmedHomes` are the ids of the added homes the user was shown.
    func importData(
        _ backup: TaskStore.AppBackup, into destination: Household, adding confirmedHomes: [UUID]? = nil
    ) async throws {
        try await withCurrentWorkspace {
            guard let current = householdIndex.activeHousehold,
                  current.id == destination.id, current.name == destination.name,
                  current.isCloudBacked == destination.isCloudBacked else {
                throw BackupImportError.staleHousehold
            }
            let homes = homePlan(for: backup)
            if let confirmedHomes, confirmedHomes != homes.added.map(\.id) { throw BackupImportError.staleHousehold }
            let restoredIndex = restoringHomes(homes, of: backup, into: current)
            let previousProfileID = profile.id
            let priorPendingRemovedIDs = await store.loadPendingRemovedProfileIDs()
            let existingState = destination.isCloudBacked
                ? await cloudSync.syncState(for: destination.id)
                : nil
            let previousSharedRecordIDs = destination.isCloudBacked
                ? sharedRecordIDs(for: destination.id).union(existingState?.pendingRestoreBaselineIDs ?? [])
                : []
            let previousSharedSupplies = destination.isCloudBacked
                ? Self.sharedSupplyNames(in: tasks).union(existingState?.pendingRestoreBaselineSupplies ?? [])
                : []
            if backup.profile.id != previousProfileID {
                // Persist the replaced profile ID before writing the new profile
                // so a retry after an index save failure or app relaunch still
                // removes the previous member from local households.
                guard await store.savePendingRemovedProfileIDs(priorPendingRemovedIDs.union([previousProfileID])) else {
                    throw BackupImportError.saveFailed
                }
            }
            if destination.isCloudBacked {
                // Persist the pre-restore baseline before writing local files so
                // a failed partial restore still deletes replaced CloudKit records
                // and orphaned supplies on retry even across an app restart.
                await cloudSync.updateSyncState(for: destination.id) {
                    $0.pendingRestoreBaselineIDs = previousSharedRecordIDs
                    $0.pendingRestoreBaselineSupplies = previousSharedSupplies
                }
            }
            do {
                try await store.importBackup(
                    backup, householdId: destination.id, mirrors: householdIndex.taskMirrors, homes: homes
                )
                // Listed last, so an added home never appears half-restored.
                if let restoredIndex, !(await store.saveHouseholdIndex(restoredIndex)) {
                    throw BackupImportError.saveFailed
                }
            } catch BackupImportError.saveFailed {
                // Atomic writes protect individual files, not the whole set.
                // Publish any partial changes before another mutation saves,
                // without propagating a failed restore to CloudKit, keeping the
                // persisted pre-restore baseline for a subsequent retry.
                _ = await replacePreviousMemberIfNeeded(previousProfileID: previousProfileID)
                await loadSerializedWorkspace()
                throw BackupImportError.saveFailed
            } catch {
                // Pre-write validation failed; nothing on disk changed, so restore
                // any prior baseline untouched.
                if backup.profile.id != previousProfileID {
                    await store.savePendingRemovedProfileIDs(priorPendingRemovedIDs)
                }
                if destination.isCloudBacked, let existingState {
                    await cloudSync.updateSyncState(for: destination.id) {
                        $0.pendingRestoreBaselineIDs = existingState.pendingRestoreBaselineIDs
                        $0.pendingRestoreBaselineSupplies = existingState.pendingRestoreBaselineSupplies
                    }
                }
                throw error
            }
            let replacedMember = await replacePreviousMemberIfNeeded(previousProfileID: previousProfileID)
            await loadSerializedWorkspace(appliesPendingProfileRemovals: false)
            guard replacedMember else {
                throw BackupImportError.saveFailed
            }
            await syncRestoredBackupToCloudIfNeeded(
                for: destination,
                previousSharedRecordIDs: previousSharedRecordIDs,
                previousSharedSupplies: previousSharedSupplies
            )
        }
    }

    /// Removes `previousProfileIDs` from `members` in non-cloud-backed households
    /// and replaces them with `restoredProfile` when a backup restores a different
    /// profile identity, preventing a duplicate solo-user entry.
    nonisolated static func replacingPreviousMembers(
        in index: HouseholdIndex,
        removing previousProfileIDs: Set<UUID>,
        with restoredProfile: UserProfile
    ) -> HouseholdIndex {
        let toRemove = previousProfileIDs.subtracting([restoredProfile.id])
        guard !toRemove.isEmpty else { return index }
        var updated = index
        for position in updated.households.indices where !updated.households[position].isCloudBacked {
            guard updated.households[position].members.contains(where: { toRemove.contains($0.id) }) else {
                continue
            }
            updated.households[position].members.removeAll { toRemove.contains($0.id) }
            updated.households[position].formerMemberIDs.subtract(toRemove)
            updated.households[position].upsertMember(restoredProfile)
        }
        return updated
    }

    private func replacePreviousMemberIfNeeded(previousProfileID: UUID) async -> Bool {
        let savedProfile = await store.loadProfile()
        var pending = await store.loadPendingRemovedProfileIDs()
        if savedProfile.id != previousProfileID {
            pending.insert(previousProfileID)
            await store.savePendingRemovedProfileIDs(pending)
        }
        let idsToRemove = pending.subtracting([savedProfile.id])
        guard !idsToRemove.isEmpty else {
            if !pending.isEmpty { await store.savePendingRemovedProfileIDs([]) }
            return true
        }
        guard let savedIndex = await store.loadHouseholdIndex() else { return false }
        let updated = Self.replacingPreviousMembers(
            in: savedIndex,
            removing: idsToRemove,
            with: savedProfile
        )
        let changed = updated.households.map { $0.members.map(\.id) } != savedIndex.households.map { $0.members.map(\.id) }
        if changed {
            guard await store.saveHouseholdIndex(updated) else { return false }
        }
        await store.savePendingRemovedProfileIDs([])
        return true
    }

    private func sharedRecordIDs(for householdID: UUID) -> Set<UUID> {
        let taskIDs = tasks.filter { !$0.isPersonal }.map(\.id)
        let completionIDs = Self.completionsForSharing(
            completions, householdID: householdID, authoredBy: profile.id
        ).map(\.id)
        return Set(taskIDs).union(completionIDs).union([profile.id])
    }

    private func syncRestoredBackupToCloudIfNeeded(
        for destination: Household,
        previousSharedRecordIDs: Set<UUID>,
        previousSharedSupplies: Set<String>
    ) async {
        guard destination.isCloudBacked,
              activeHouseholdId == destination.id,
              activeHousehold.isCloudBacked else { return }
        let restoredSharedRecordIDs = sharedRecordIDs(for: destination.id)
        let removedIDs = previousSharedRecordIDs.subtracting(restoredSharedRecordIDs)
        let restoredSharedSupplies = Self.sharedSupplyNames(in: tasks)
        let removedSupplies = previousSharedSupplies.subtracting(restoredSharedSupplies)
        await queueCloudDeletion(of: removedIDs, in: destination.id)
        await cloudSync.queueSupplyDeletion(of: removedSupplies, in: destination.id)
        await cloudSync.cancelSupplyDeletion(of: restoredSharedSupplies, in: destination.id)
        await cloudSync.updateSyncState(for: destination.id) {
            $0.pendingDeletions.subtract(restoredSharedRecordIDs)
            $0.pendingRestoreBaselineIDs.removeAll()
            $0.pendingRestoreBaselineSupplies.removeAll()
        }
        await cloudSync.forgetMirror(of: destination.id)
        enqueueCloudPush(for: destination.id)
    }

    enum ResetError: LocalizedError {
        case iCloudNotAnswering

        var errorDescription: String? {
            "iCloud Drive isn’t responding, so the copies of your data there can’t be erased yet. Nothing was deleted. Try again in a few minutes."
        }
    }

    func resetAll() async throws {
        // A home added on another device needs its share removed too.
        try await withCurrentWorkspace {
            try await resetAllWhileSerialized()
        }
    }

    private func resetAllWhileSerialized() async throws {
        guard await !store.isICloudStalled else { throw ResetError.iCloudNotAnswering }
        // Reset clears every local household, so revoke/leave every known
        // CloudKit share first. If that cannot complete, keep local state so
        // the user is not left with an inaccessible shared household.
        try await removeCloudKitDataBeforeLocalDeletion(from: householdIndex.households)
        guard await store.resetAllData() else {
            throw CocoaError(.fileWriteUnknown)
        }
        await ckSync.forgetAllZoneCaches()
        cloudSync.resetAll()
        invitations.resetAll()
        // Pending and delivered local notifications reference the data being
        // erased — a stale streak warning or per-task reminder firing after a
        // reset would advertise state that no longer exists.
        notificationManager?.cancelAll()
        // Clear one-shot migration flags so a fresh load seeds a new default
        // household; clear onboarding flags so ContentView falls back to the
        // welcome screen the same way a fresh install would.
        defaults.removeObject(forKey: PrefKey.householdsLayoutMigratedV2)
        defaults.removeObject(forKey: PrefKey.defaultHouseholdId)
        PrefKey.clearOnboardingState(defaults)
        defaults.removeObject(forKey: PrefKey.householdSharingEnabled)
        tasks = []
        profile = UserProfile()
        completions = []
        supplyStock = [:]
        missingCloudData = TaskStore.MissingCloudData()
        householdActivityFeed = []
        pendingNameClash = nil
        celebrationQueue = []
        lostAccessHouseholdIDs = []
        cloudSyncProblems = [:]
        var freshIndex = makeFreshDefaultIndex(members: [profile])
        // The user's other devices still hold the erased households' files.
        freshIndex.recordRemoval(ofAllIn: householdIndex)
        householdIndex = freshIndex
        await saveCurrentWorkspaceWhileSerialized()
    }
}
