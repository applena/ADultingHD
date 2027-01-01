import Foundation
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "DataStore")

/// Completing chores and editing tasks, avatars, supplies and the streak.
extension DataStore {
    // MARK: - Complete Task

    /// Run a user-initiated mutation only if the household that originated
    /// the action is still active when its serialized turn begins. Reloads or
    /// switches queued ahead of the action can otherwise redirect a stale
    /// task/supply value into a different household. The mutation may find
    /// newer data than the caller saw, so it looks up its records itself.
    func mutateActiveWorkspace(
        expectedHouseholdID: UUID,
        _ mutation: @MainActor () async -> Void
    ) async {
        await withCurrentWorkspace {
            guard activeHouseholdId == expectedHouseholdID else { return }
            await mutation()
        }
    }

    // Capture the action time before waiting for serialized workspace access.
    func completeTask(_ task: HouseholdTask, notes: String? = nil, at actionTime: Date = Date()) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            guard let currentTask = tasks.first(where: { $0.id == task.id }),
                  !Self.isDuplicateCompletion(
                      of: currentTask.id, by: profile.id, in: expectedHouseholdID,
                      at: actionTime, among: completions
                  ) else { return }
            await completeTaskWhileSerialized(currentTask, notes: notes, at: actionTime)
        }
    }

    func recentCompletions(for taskID: UUID) -> [TaskCompletion] {
        guard tasks.contains(where: { $0.id == taskID }) else { return [] }
        let householdID = activeHouseholdId
        let limit = 20
        var recent: [TaskCompletion] = []
        // Workspace and legacy completion files are loaded separately, so
        // their combined history may be out of order. Keep only the newest rows.
        for completion in completions
            where completion.taskId == taskID && completion.matchesHouseholdOrLegacy(householdID) {
            let position = recent.firstIndex { $0.completedAt < completion.completedAt } ?? recent.endIndex
            guard position < limit else { continue }
            if recent.count == limit { recent.removeLast() }
            recent.insert(completion, at: position)
        }
        return recent
    }

    /// Completion is not idempotent (each one records XP and coins), so a
    /// second completion of the same task by the same person within this
    /// window is treated as a double tap, whichever screen it came from.
    static let duplicateCompletionWindow: TimeInterval = 2

    static func isDuplicateCompletion(
        of taskID: UUID, by profileID: UUID, in householdID: UUID, at date: Date,
        among completions: [TaskCompletion]
    ) -> Bool {
        completions.contains {
            $0.taskId == taskID
                && $0.matchesHouseholdOrLegacy(householdID)
                && $0.isBy(profileID)
                && abs(date.timeIntervalSince($0.completedAt)) < duplicateCompletionWindow
        }
    }

    private func completeTaskWhileSerialized(_ task: HouseholdTask, notes: String?, at actionTime: Date) async {
        refreshStreakState(asOf: actionTime)
        let previousLevel = profile.level
        let previousStreak = profile.currentStreak

        // 1. The reward rules decide what this completion changes.
        let result = RewardEngine.complete(
            task,
            notes: notes,
            profile: profile,
            householdID: activeHouseholdId,
            tasks: tasks,
            householdCompletions: activeHouseholdCompletions,
            ownCompletions: personalCompletions,
            now: actionTime,
            calendar: .current,
            allowedAchievementIDs: unlocksAllAchievements() ? nil : StoreManager.freeAchievementIDs
        )
        let completion = result.record

        // 2. Apply it.
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = result.task
            notificationManager?.scheduleTaskReminder(for: result.task)
        }
        completions.insert(completion, at: 0)
        profile = result.profile

        // 3. Effects: streak reminder, celebration, haptics. Before the save,
        // so tap feedback never waits on disk.
        notificationManager?.syncStreakReminder(streak: profile.currentStreak, lastActiveDate: profile.lastActiveDate)
        // The XP toast first, then any bigger moment it caused.
        let newAchievementName = result.newAchievements.first
            .map { id in allAchievements.first { $0.id == id }?.name ?? "Achievement" }
        let types = CelebrationType.sequence(
            xpGained: completion.totalXP,
            previousLevel: previousLevel,
            newLevel: profile.level,
            newAchievementName: newAchievementName,
            previousStreak: previousStreak,
            streak: profile.currentStreak
        )
        celebrationQueue.append(contentsOf: types.map { Celebration(type: $0) })
        switch types.last {
        case .levelUp: FeedbackManager.levelUp()
        case .achievement: FeedbackManager.achievementUnlocked()
        case .streakMilestone: FeedbackManager.streakMilestone()
        default: FeedbackManager.taskCompleted()
        }

        // 4. Persist.
        await saveCurrentWorkspaceWhileSerialized()
        if completion.periodBonusTotal > 0 {
            logger.info("Applied consistency bonus: +\(completion.periodBonusTotal)XP")
        }
        logger.info("Completed '\(task.name)' +\(completion.xpEarned)XP +\(completion.streakBonus) streak bonus")
    }

    /// Reverses a same-day task completion — the paired action to
    /// `completeTask` that lets the Dashboard's "Completed Tasks" section
    /// undo an accidental checkmark tap. XP, coins, and the completion
    /// count roll back exactly, including any daily/weekly/monthly
    /// consistency bonus this specific completion triggered (see
    /// `TaskCompletion.periodBonuses`) — the "already awarded" gate for
    /// that period is cleared too, so the bonus can genuinely be re-earned
    /// if the day/week/month is completed for real afterward. Unlocked
    /// achievements are intentionally left alone, matching how most
    /// gamified apps treat achievements as permanent once earned. Streak and
    /// best-streak values are recalculated from the remaining completion
    /// history, so undoing a restart or record-setting day is also exact.
    func uncompleteTask(_ completion: TaskCompletion) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            guard let currentCompletion = completions.first(where: { $0.id == completion.id }),
                  canUndoCompletion(currentCompletion) else { return }
            await uncompleteTaskWhileSerialized(currentCompletion)
        }
    }

    private func uncompleteTaskWhileSerialized(_ completion: TaskCompletion) async {
        guard let idx = completions.firstIndex(where: { $0.id == completion.id }) else { return }
        completions.remove(at: idx)
        if !completion.isPersonal {
            await queueCloudDeletion(of: [completion.id], in: completion.householdId ?? activeHouseholdId)
        }

        let periodBonusTotal = completion.periodBonusTotal
        profile.totalXP = max(0, profile.totalXP - completion.totalXP - periodBonusTotal)
        // Period bonuses are never added to coins in `completeTask` — only
        // the completion's own XP is, so only that (not the period bonus)
        // comes back out here. The `max(0, ...)` clamp also means coins
        // already spent (e.g. in the Avatar Shop) between completing and
        // undoing are forgiven rather than tracked as a deficit — accepted
        // as the simplest safe behavior for what should be a rare window.
        profile.coins = max(0, profile.coins - completion.totalXP)
        profile.totalTasksCompleted = max(0, profile.totalTasksCompleted - 1)

        if let taskIdx = tasks.firstIndex(where: { $0.id == completion.taskId }) {
            let householdID = activeHouseholdId
            let lastRemaining = completions.lazy
                .filter { $0.taskId == completion.taskId && $0.matchesHouseholdOrLegacy(householdID) }
                .map(\.completedAt)
                .max()
            tasks[taskIdx].lastCompleted = lastRemaining
            let hasLaterCompletion = lastRemaining.map { $0 > completion.completedAt } ?? false
            if tasks[taskIdx].scheduledOverrideDate == nil,
               !hasLaterCompletion,
               let oneTimeDueDate = completion.oneTimeDueDate {
                tasks[taskIdx].scheduledOverrideDate = oneTimeDueDate
            }
            syncReminder(for: tasks[taskIdx])
        }

        refreshStreakState()

        await saveCurrentWorkspaceWhileSerialized()
        logger.info("Uncompleted '\(completion.taskName)' -\(completion.totalXP + periodBonusTotal)XP")
    }

    // MARK: - Achievements

    /// Unlocks what a Pro player has already earned. Silent: a batch of old
    /// milestones shouldn't bury the screen in celebrations. Does nothing
    /// before the workspace loads; loading runs it itself.
    func unlockEarnedAchievements() async {
        guard isLoaded else { return }
        await withCurrentWorkspace {
            await unlockEarnedAchievementsWhileSerialized()
        }
    }

    func unlockEarnedAchievementsWhileSerialized() async {
        guard isLoaded, unlocksAllAchievements() else { return }
        let earned = RewardEngine.retroactiveAchievements(profile: profile)
        guard !earned.isEmpty else { return }
        profile.unlockedAchievements.append(contentsOf: earned)
        await saveCurrentWorkspaceWhileSerialized()
    }

    // MARK: - Task Management

    /// Schedules or cancels `task`'s local reminder to match its current
    /// `isActive` state. Called after any mutation that could change
    /// whether a reminder should exist or what occurrence it should fire
    /// against — completion, activation toggle, add, or edit.
    private func syncReminder(for task: HouseholdTask) {
        if task.isActive {
            notificationManager?.scheduleTaskReminder(for: task)
        } else {
            notificationManager?.cancelTaskReminder(for: task)
        }
    }

    private func persistActiveTasksWhileSerialized(pendingEditTaskID: UUID? = nil) async {
        let householdID = activeHouseholdId
        let snapshot = tasks
        guard let household = householdIndex.households.first(where: { $0.id == householdID }) else { return }
        await store.saveTasks(snapshot, for: householdID, mirror: household.taskMirror)
        if let pendingEditTaskID, household.isCloudBacked {
            await cloudSync.recordPendingTaskEdit(pendingEditTaskID, in: householdID)
        }
        updateWidgetData()
        enqueueCloudPush(for: householdID)
    }

    func toggleTask(_ task: HouseholdTask) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            // The opposite of what the user saw: if another device already
            // paused the chore, tapping "Pause" must not resume it.
            await setTaskActiveWhileSerialized(!task.isActive, id: task.id)
        }
    }

    private func setTaskActiveWhileSerialized(_ isActive: Bool, id: UUID) async {
        if let idx = tasks.firstIndex(where: { $0.id == id }) {
            tasks[idx].isActive = isActive
            syncReminder(for: tasks[idx])
            await persistActiveTasksWhileSerialized(pendingEditTaskID: tasks[idx].isPersonal ? nil : tasks[idx].id)
        }
    }

    /// Personal tasks belong to the device user even when the active
    /// household has several members. Keep the assignee invariant here, at
    /// the storage boundary, so non-form callers cannot assign one to a
    /// housemate accidentally.
    private func normalizePersonalAssignment(_ task: HouseholdTask) -> HouseholdTask {
        var normalized = task
        if normalized.isPersonal {
            normalized.defaultAssigneeId = profile.id
        }
        return normalized
    }

    func addCustomTask(_ task: HouseholdTask) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            await addCustomTaskWhileSerialized(task)
        }
    }

    private func addCustomTaskWhileSerialized(_ task: HouseholdTask) async {
        let previousSharedSupplies = Self.sharedSupplyNames(in: tasks)
        var normalizedTask = normalizePersonalAssignment(task.withDefaultSchedule())
        normalizedTask.createdBy = normalizedTask.createdBy ?? profile.id
        tasks.append(normalizedTask)
        syncReminder(for: normalizedTask)
        if !normalizedTask.isPersonal {
            await cloudSync.cancelSupplyDeletion(of: Set(normalizedTask.supplies), in: activeHouseholdId)
        }
        await mirrorPrivateSupplyStockIfSharedSuppliesChanged(from: previousSharedSupplies)
        await persistActiveTasksWhileSerialized(pendingEditTaskID: normalizedTask.isPersonal ? nil : normalizedTask.id)
    }

    /// Custom tasks this user added, counted against the free-tier limit.
    var customTaskCount: Int {
        Self.customTaskCount(
            tasks, by: profile.id, inOwnHousehold: activeHousehold.ownerIsCurrentUser
        )
    }

    private static let templateNames = Set(
        taskCatalog.map(\.name.nameKey) + seasonalSuggestions.map(\.name.nameKey)
    )

    /// Tasks added from a built-in or seasonal template never count, nor do
    /// a housemate's. Older tasks that predate `createdBy` fall back to a
    /// name check, and only in a household this user owns.
    static func customTaskCount(_ tasks: [HouseholdTask], by profileID: UUID, inOwnHousehold: Bool) -> Int {
        tasks.filter { task in
            if task.templateID != nil { return false }
            if let creator = task.createdBy { return creator == profileID }
            return inOwnHousehold && !templateNames.contains(task.name.nameKey)
        }.count
    }

    func deleteTask(_ task: HouseholdTask) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            guard let currentTask = tasks.first(where: { $0.id == task.id }) else { return }
            await deleteTaskWhileSerialized(currentTask)
        }
    }

    private func deleteTaskWhileSerialized(_ task: HouseholdTask) async {
        let previousSharedSupplies = Self.sharedSupplyNames(in: tasks)
        tasks.removeAll { $0.id == task.id }
        let newSharedSupplies = Self.sharedSupplyNames(in: tasks)
        if !task.isPersonal {
            await queueCloudDeletion(of: [task.id], in: activeHouseholdId)
            let orphanedSupplies = Set(task.supplies).subtracting(newSharedSupplies)
            await queueCloudSupplyDeletion(of: orphanedSupplies, in: activeHouseholdId)
        }
        await mirrorPrivateSupplyStockIfSharedSuppliesChanged(from: previousSharedSupplies)
        notificationManager?.cancelTaskReminder(for: task)
        await persistActiveTasksWhileSerialized()
    }

    func updateTask(_ task: HouseholdTask) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            await updateTaskWhileSerialized(task)
        }
    }

    private func updateTaskWhileSerialized(_ task: HouseholdTask) async {
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            let previousTask = tasks[idx]
            let previousIsPersonal = previousTask.isPersonal
            let previousSupplies = previousTask.supplies
            var updated = normalizePersonalAssignment(task)
            keepCompletionProgress(of: previousTask, in: &updated)
            if previousTask.recurrenceRule != updated.recurrenceRule {
                // Editing the recurrence rule of a task that's never been
                // completed gives it a fresh start instead of re-anchoring to
                // a stale creation date — see `HouseholdTask.createdAt`. A
                // completed task's occurrence depends only on
                // `lastCompleted`, so this is a no-op for it either way.
                if updated.lastCompleted == nil {
                    updated.createdAt = Date()
                }
                // A recurring schedule edit supersedes any prior manual
                // reschedule. An unscheduled target may intentionally carry
                // an override as its one-time due date, including the same
                // date a recurring task was already manually moved to.
                if updated.frequency != .unscheduled {
                    updated.scheduledOverrideDate = nil
                }
            }
            let previousSharedSupplies = Self.sharedSupplyNames(in: tasks)
            tasks[idx] = updated
            syncReminder(for: updated)
            await mirrorPrivateSupplyStockIfSharedSuppliesChanged(from: previousSharedSupplies)
            switch (previousIsPersonal, updated.isPersonal) {
            case (false, true): await makePersonalWhileSerialized(updated, previousSupplies: previousSupplies)
            case (true, false):
                // Its earlier completions stay personal; from now on it is
                // pushed like any changed shared task.
                await cloudSync.cancelDeletion(of: updated.id, in: activeHouseholdId)
                await cloudSync.cancelSupplyDeletion(of: Set(updated.supplies), in: activeHouseholdId)
                await persistActiveTasksWhileSerialized(pendingEditTaskID: updated.id)
            case (false, false):
                let orphanedSupplies = Set(previousSupplies)
                    .subtracting(updated.supplies)
                    .subtracting(Self.sharedSupplyNames(in: tasks))
                await queueCloudSupplyDeletion(of: orphanedSupplies, in: activeHouseholdId)
                await cloudSync.cancelSupplyDeletion(of: Set(updated.supplies), in: activeHouseholdId)
                let sharedChanged = CloudMirror.fingerprint(of: previousTask) != CloudMirror.fingerprint(of: updated)
                await persistActiveTasksWhileSerialized(pendingEditTaskID: sharedChanged ? updated.id : nil)
            case (true, true):
                await persistActiveTasksWhileSerialized()
            }
        }
    }

    /// An edit form saves the whole task it was opened with. Only completing
    /// and undoing change `lastCompleted`, so one that happened meanwhile
    /// stays, and so does its effect on the one-off date it used up or
    /// restored. A date chosen in the form wins.
    private func keepCompletionProgress(of current: HouseholdTask, in edited: inout HouseholdTask) {
        guard edited.lastCompleted != current.lastCompleted else { return }
        let wasUndone = (edited.lastCompleted ?? .distantPast) > (current.lastCompleted ?? .distantPast)
        edited.lastCompleted = current.lastCompleted
        if wasUndone {
            edited.scheduledOverrideDate = edited.scheduledOverrideDate ?? current.scheduledOverrideDate
            return
        }
        guard let date = edited.scheduledOverrideDate,
              let completion = completions.first(where: {
                  $0.taskId == current.id && $0.completedAt == current.lastCompleted
              }),
              let usedDate = completion.oneTimeDueDate,
              Calendar.current.isDate(date, inSameDayAs: usedDate) else { return }
        edited.scheduledOverrideDate = current.scheduledOverrideDate
    }

    /// Moving a supply into or out of the shared set changes what the private
    /// iCloud copy holds but not the local stock, so the write is forced.
    /// Personal levels another device saved since the last load are taken
    /// first, so that write can't replace them with stale ones.
    private func mirrorPrivateSupplyStockIfSharedSuppliesChanged(from previousSharedSupplies: Set<String>) async {
        guard activeHousehold.taskMirror == .privateOnly else { return }
        let sharedSupplies = Self.sharedSupplyNames(in: tasks)
        guard sharedSupplies != previousSharedSupplies else { return }
        let saved = await store.loadSupplyStock(
            for: activeHouseholdId, mirror: .privateOnly, sharedSupplies: previousSharedSupplies
        )
        supplyStock.merge(saved) { _, savedLevel in savedLevel }
        await store.saveSupplyStock(
            supplyStock,
            for: activeHouseholdId,
            mirror: .privateOnly,
            sharedSupplies: sharedSupplies,
            forceMirrorUpdate: true
        )
    }

    /// A shared task made personal leaves the household's zone, with this
    /// household's completions of it and any supplies no longer referenced by
    /// a remaining shared task: housemates' devices drop them as deleted, and
    /// the user's other devices get them back as personal through iCloud Documents.
    private func makePersonalWhileSerialized(_ task: HouseholdTask, previousSupplies: [String]) async {
        let householdID = activeHouseholdId
        let before = completions
        completions = TaskCompletion.markingPersonal(completions, taskIDs: [task.id], in: householdID)
        let marked = zip(before, completions).filter { !$0.isPersonal && $1.isPersonal }.map(\.1.id)
        let remainingSharedSupplies = Self.sharedSupplyNames(in: tasks)
        let orphanedSupplies = Set(previousSupplies).union(task.supplies).subtracting(remainingSharedSupplies)
        await queueCloudDeletion(of: Set(marked).union([task.id]), in: householdID)
        await queueCloudSupplyDeletion(of: orphanedSupplies, in: householdID)
        await saveCurrentWorkspaceWhileSerialized(savesProfile: false)
    }

    /// Moves `task`'s next occurrence to `date` for this cycle only — the
    /// drag-to-reschedule action in `ScheduleView`'s week view (issue #25).
    /// Scoped to a single occurrence: the task's recurring
    /// `frequency`/`scheduledWeekdays`/`scheduledDayOfMonth` are untouched,
    /// and completing the task later clears the override (see
    /// `completeTask`). Rejects a `date` before today — the week view lets
    /// you browse past weeks via the date picker, but rescheduling into the
    /// past would just make the task instantly and confusingly "N days
    /// overdue." Dropping a task back onto the day it's already shown on is
    /// a no-op, including an overdue task dropped back onto "today" — it's
    /// displayed there via carry-forward (see `Recurrence`'s doc comment),
    /// not because today is its true occurrence, so the no-op check uses
    /// `DerivedTaskState.isShown`, the rule Schedule buckets by, rather than comparing
    /// `date` against the raw occurrence directly. A thin wrapper around
    /// `updateTask` — it shares that method's persistence (dual-write,
    /// reminder sync) rather than a heavier one-off, and `RecurrenceRule`
    /// excludes `scheduledOverrideDate` so this can't spuriously trigger the
    /// never-completed-task `createdAt` reset meant for real schedule edits.
    /// Returns false when the move was refused (a past day, or the task is
    /// gone), so callers can show the real result.
    @discardableResult
    func rescheduleTask(_ task: HouseholdTask, to date: Date, on referenceDate: Date = Date(), calendar: Calendar = .current) async -> Bool {
        let expectedHouseholdID = activeHouseholdId
        var moved = false
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            guard let currentTask = tasks.first(where: { $0.id == task.id }) else { return }
            moved = await rescheduleTaskWhileSerialized(currentTask, to: date, on: referenceDate, calendar: calendar)
        }
        return moved
    }

    private func rescheduleTaskWhileSerialized(
        _ task: HouseholdTask,
        to date: Date,
        on referenceDate: Date,
        calendar: Calendar
    ) async -> Bool {
        let today = calendar.startOfDay(for: referenceDate)
        let targetDay = calendar.startOfDay(for: date)
        guard targetDay >= today else { return false }

        // Already shown there: nothing to change, but the task is where asked.
        if let currentOccurrence = task.nextOccurrence(calendar: calendar),
           DerivedTaskState.isShown(occurrence: currentOccurrence, on: targetDay, today: today, calendar: calendar) {
            return true
        }

        var updated = task
        updated.scheduledOverrideDate = targetDay
        await updateTaskWhileSerialized(updated)
        return true
    }

    /// Save exactly the catalog and custom tasks the user selected during
    /// onboarding. Fresh households start empty; nothing is assigned merely
    /// because a room was selected.
    func seedOnboardingTasks(recommendedTasks: [CatalogTask], customTasks: [HouseholdTask] = []) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            await seedOnboardingTasksWhileSerialized(
                recommendedTasks: recommendedTasks,
                customTasks: customTasks
            )
        }
    }

    /// Adds the chosen starter tasks to the active household. Never removes
    /// or replaces anything: names already present (case- and
    /// whitespace-insensitive) are skipped.
    private func seedOnboardingTasksWhileSerialized(
        recommendedTasks: [CatalogTask],
        customTasks: [HouseholdTask]
    ) async {
        var names = Set(tasks.map { $0.name.nameKey })
        let today = Calendar.current.startOfDay(for: Date())
        let catalogTasks = recommendedTasks.compactMap { catalogTask -> HouseholdTask? in
            let key = catalogTask.name.nameKey
            guard !key.isEmpty, names.insert(key).inserted else { return nil }
            var task = catalogTask.toHouseholdTask()
            // The home screen is the final onboarding destination, so make
            // every selected catalog task immediately visible there. Its
            // normal recurrence remains intact after this first occurrence.
            task.scheduledOverrideDate = today
            return task
        }
        let additionalTasks = customTasks.compactMap { customTask -> HouseholdTask? in
            let key = customTask.name.nameKey
            guard !key.isEmpty, names.insert(key).inserted else { return nil }
            var task = normalizePersonalAssignment(customTask.withDefaultSchedule())
            task.createdBy = profile.id
            return task
        }
        let selectedTasks = catalogTasks + additionalTasks
        guard !selectedTasks.isEmpty else { return }

        tasks.append(contentsOf: selectedTasks)
        for task in selectedTasks { syncReminder(for: task) }
        await persistActiveTasksWhileSerialized()
    }

    // MARK: - Avatar

    /// Owns and equips an item without debiting coins. The single place avatar
    /// acquisition happens, so any future side effect applies to every path.
    func grantAvatarItem(_ item: AvatarItem) async {
        await withCurrentWorkspace {
            await grantAvatarItemWhileSerialized(item)
        }
    }

    private func grantAvatarItemWhileSerialized(_ item: AvatarItem) async {
        profile.avatarState.purchase(item)
        profile.avatarState.equip(item)
        await saveCurrentWorkspaceWhileSerialized()
    }

    func purchaseAvatarItem(_ item: AvatarItem) async {
        await withCurrentWorkspace {
            // Another device may have bought it, or spent the coins.
            if !profile.avatarState.owns(item.id) {
                guard profile.coins >= item.cost else { return }
                profile.coins -= item.cost
            }
            await grantAvatarItemWhileSerialized(item)
        }
    }

    func equipAvatarItem(_ item: AvatarItem) async {
        await withCurrentWorkspace {
            profile.avatarState.equip(item)
            await saveCurrentWorkspaceWhileSerialized()
        }
    }

    // MARK: - Supply Stock

    /// Counts and shopping list for exactly the supplies the Supplies screen
    /// lists (`allSupplies`). Read once per view body.
    var supplySummary: SupplySummary {
        SupplySummary(stock: supplyStock, listedSupplies: allSupplies.keys)
    }

    func setSupplyStock(_ supply: String, stock: SupplyStock) async {
        let expectedHouseholdID = activeHouseholdId
        await mutateActiveWorkspace(expectedHouseholdID: expectedHouseholdID) {
            supplyStock[supply] = stock
            let sharedSupplies = Self.sharedSupplyNames(in: tasks)
            await store.saveSupplyStock(
                supplyStock,
                for: activeHouseholdId,
                mirror: activeHousehold.taskMirror,
                sharedSupplies: sharedSupplies
            )
            if activeHousehold.isCloudBacked, sharedSupplies.contains(supply) {
                await cloudSync.recordPendingSupplyEdit(supply, in: activeHouseholdId)
            }
            enqueueCloudPush(for: activeHouseholdId)
        }
    }

    // MARK: - Streak

    /// Recomputes streak state from the completion log — and, as a side
    /// effect, re-plans the streak-at-risk notification to match (see
    /// `NotificationManager.syncStreakReminder`; a no-op when the plan is
    /// unchanged).
    func refreshStreakState(asOf date: Date = Date()) {
        let summary = Recurrence.computeStreak(
            from: personalCompletions,
            retainedDays: profile.retainedActiveDays,
            asOf: date,
            calendar: .current
        )
        profile.currentStreak = summary.currentStreak
        profile.longestStreak = summary.longestStreak
        profile.lastActiveDate = summary.lastActiveDate
        notificationManager?.syncStreakReminder(streak: profile.currentStreak, lastActiveDate: profile.lastActiveDate)
    }
}
