import Foundation

/// Serialized operations for the household index and its scoped task/stock
/// workspace. This boundary owns file-operation ordering; DataStore publishes
/// completed snapshots to the UI without maintaining a parallel scheduler.
@MainActor
final class HouseholdWorkspaceStore {
    private enum OperationState {
        case idle
        case occupied(waiters: [CheckedContinuation<Void, Never>])
    }

    enum Transition {
        case upsertAndActivate(Household)
        case replaceAndActivate(removedID: UUID, household: Household)
        case activate(UUID)
        case removeAndActivate(removedID: UUID, activeID: UUID)
        case removeInactive(UUID)

        /// The household this removes from the device, if any.
        nonisolated var removedID: UUID? {
            switch self {
            case .upsertAndActivate, .activate: nil
            case .replaceAndActivate(let removedID, let household): removedID == household.id ? nil : removedID
            case .removeAndActivate(let removedID, _), .removeInactive(let removedID): removedID
            }
        }
    }

    /// Deleting `id`: drop it if inactive, else switch to another household,
    /// else start over in `fresh`.
    nonisolated static func deleting(
        _ id: UUID, from index: HouseholdIndex, fresh: @autoclosure () -> Household
    ) -> Transition {
        if index.activeHouseholdId != id { return .removeInactive(id) }
        if let next = index.households.first(where: { $0.id != id }) {
            return .removeAndActivate(removedID: id, activeID: next.id)
        }
        return .replaceAndActivate(removedID: id, household: fresh())
    }

    /// Leaving the joined household `id` for onboarding: switch to a
    /// household this user owns, else start over in `fresh`.
    nonisolated static func leaving(
        _ id: UUID, from index: HouseholdIndex, fresh: @autoclosure () -> Household
    ) -> Transition {
        if let owned = index.households.first(where: \.ownerIsCurrentUser) {
            return .removeAndActivate(removedID: id, activeID: owned.id)
        }
        return .replaceAndActivate(removedID: id, household: fresh())
    }

    /// `index` with household `id` renamed; nil when it's gone. A rename by
    /// the user ends its first-launch bootstrap status; onboarding naming
    /// keeps it.
    nonisolated static func renaming(
        _ id: UUID, to name: String, in index: HouseholdIndex, keepsBootstrap: Bool = false
    ) -> HouseholdIndex? {
        guard let position = index.households.firstIndex(where: { $0.id == id }) else { return nil }
        var index = index
        index.households[position].name = name
        if !keepsBootstrap { index.households[position].isOnboardingBootstrap = false }
        return index
    }

    enum WorkspaceUpdate {
        case unchanged
        case loaded(tasks: [HouseholdTask], supplyStock: [String: SupplyStock])
    }

    struct Snapshot {
        let householdIndex: HouseholdIndex
        let workspaceUpdate: WorkspaceUpdate
    }

    private let store: TaskStore
    private var operationState: OperationState = .idle

    init(store: TaskStore) {
        self.store = store
    }

    /// Serialize every operation that reads or changes the active household
    /// workspace. Reloads, CloudKit pulls, and typed transitions all cross
    /// this boundary, so DataStore never has to coordinate an in-flight file
    /// snapshot with its own parallel lock state.
    func withSerializedAccess<Result>(
        _ operation: @MainActor () async throws -> Result
    ) async rethrows -> Result {
        await acquireAccess()
        defer { releaseAccess() }
        return try await operation()
    }

    private func acquireAccess() async {
        switch operationState {
        case .idle:
            operationState = .occupied(waiters: [])
        case .occupied(var waiters):
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
                operationState = .occupied(waiters: waiters)
            }
        }
    }

    private func releaseAccess() {
        guard case .occupied(var waiters) = operationState else {
            assertionFailure("Released an idle household workspace")
            return
        }
        guard !waiters.isEmpty else {
            operationState = .idle
            return
        }
        let next = waiters.removeFirst()
        operationState = .occupied(waiters: waiters)
        next.resume()
    }

    /// `profile` is added to the household that opens; nil leaves its members
    /// alone while the user's own profile hasn't loaded.
    func commit(
        _ transition: Transition,
        to currentIndex: HouseholdIndex,
        profile: UserProfile?
    ) async -> Snapshot {
        var index = currentIndex
        var removedIDs: [UUID] = []
        var shouldLoadWorkspace = false

        switch transition {
        case .upsertAndActivate(let household):
            let isNew = upsert(household, profile: profile, in: &index)
            if isNew {
                await seedEmptyWorkspace(for: household.id, mirror: household.taskMirror)
            }
            index.activeHouseholdId = household.id
            shouldLoadWorkspace = true

        case .replaceAndActivate(let removedID, let household):
            if removedID != household.id {
                index.removeHousehold(removedID)
                removedIDs.append(removedID)
            }
            let isNew = upsert(household, profile: profile, in: &index)
            if isNew {
                await seedEmptyWorkspace(for: household.id, mirror: household.taskMirror)
            }
            index.activeHouseholdId = household.id
            shouldLoadWorkspace = true

        case .activate(let householdID):
            guard index.households.contains(where: { $0.id == householdID }) else {
                return Snapshot(householdIndex: currentIndex, workspaceUpdate: .unchanged)
            }
            index.activeHouseholdId = householdID
            upsert(profile: profile, in: &index, householdID: householdID)
            shouldLoadWorkspace = true

        case .removeAndActivate(let removedID, let activeID):
            guard removedID != activeID,
                  index.households.contains(where: { $0.id == activeID }) else {
                return Snapshot(householdIndex: currentIndex, workspaceUpdate: .unchanged)
            }
            index.removeHousehold(removedID)
            removedIDs.append(removedID)
            index.activeHouseholdId = activeID
            upsert(profile: profile, in: &index, householdID: activeID)
            shouldLoadWorkspace = true

        case .removeInactive(let householdID):
            guard householdID != index.activeHouseholdId else {
                return Snapshot(householdIndex: currentIndex, workspaceUpdate: .unchanged)
            }
            index.removeHousehold(householdID)
            removedIDs.append(householdID)
        }

        index.schemaVersion = HouseholdIndex.currentSchemaVersion
        await store.saveHouseholdIndex(index)
        for removedID in removedIDs {
            await store.deleteHouseholdDirectory(removedID)
        }

        guard shouldLoadWorkspace else {
            return Snapshot(householdIndex: index, workspaceUpdate: .unchanged)
        }
        let activeHouseholdID = index.activeHouseholdId
        let activeMirror = index.taskMirror(for: activeHouseholdID)
        let tasks = await store.loadTasks(for: activeHouseholdID, mirror: activeMirror)
        let supplyStock = await store.loadSupplyStock(
            for: activeHouseholdID,
            mirror: activeMirror,
            sharedSupplies: DataStore.sharedSupplyNames(in: tasks)
        )
        return Snapshot(
            householdIndex: index,
            workspaceUpdate: .loaded(
                tasks: tasks,
                supplyStock: supplyStock
            )
        )
    }

    /// Returns true when the household was inserted rather than updated.
    private func upsert(
        _ household: Household,
        profile: UserProfile?,
        in index: inout HouseholdIndex
    ) -> Bool {
        var household = household
        if let profile { household.upsertMember(profile) }

        if let householdIndex = index.households.firstIndex(where: { $0.id == household.id }) {
            index.households[householdIndex] = household
            return false
        }
        index.households.append(household)
        return true
    }

    private func upsert(
        profile: UserProfile?,
        in index: inout HouseholdIndex,
        householdID: UUID
    ) {
        guard let profile, let householdIndex = index.households.firstIndex(where: { $0.id == householdID }) else { return }
        index.households[householdIndex].upsertMember(profile)
    }

    private func seedEmptyWorkspace(for householdID: UUID, mirror: TaskMirror) async {
        await store.saveTasks([], for: householdID, mirror: mirror)
        await store.saveSupplyStock([:], for: householdID, mirror: mirror)
    }
}
