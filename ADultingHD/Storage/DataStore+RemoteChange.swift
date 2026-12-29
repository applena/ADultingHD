extension DataStore {
    /// Pull for a CloudKit silent push, returning only once the pull is done
    /// so iOS doesn't suspend the app first. A background launch may get here
    /// before the app's startup work has run, or without it running at all.
    /// Pushes that arrive before the pull starts share it.
    func handleRemoteCloudKitChange() async -> RemoteCloudKitChangeResult {
        guard isHouseholdSharingEnabled else { return .noData }
        if let queued = queuedRemoteChangePull { return await queued.value }
        let pull = Task { await pullForRemoteChange() }
        queuedRemoteChangePull = pull
        return await pull.value
    }

    private func pullForRemoteChange() async -> RemoteCloudKitChangeResult {
        // `load()` and `pullFromCloudKit()` return early while another run is
        // in progress, so wait for it before each.
        await reloads.waitUntilIdle()
        if !isLoaded { await load() }
        // Household activity is only posted once permission is known.
        await notificationManager?.checkAuthorizationStatus()
        if !ckSync.isAvailable { await ckSync.setup() }
        await reloads.waitUntilIdle()
        // From here a later push may describe a change this pull misses.
        queuedRemoteChangePull = nil
        guard activeHousehold.isCloudBacked else { return .noData }
        guard ckSync.isAvailable else {
            cloudSyncProblems[activeHouseholdId] = .iCloudUnavailable
            return .failed
        }
        return await pullFromCloudKit() ? .newData : .failed
    }
}
