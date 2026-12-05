import Foundation

/// Collapses bursts of reload requests and keeps a reload and a CloudKit
/// pull from running at the same time. A request that arrives while one
/// runs is remembered (a CloudKit pull outranks a local reload, since a pull
/// also refreshes local state) and run once afterward, so the latest change
/// is never lost. `HouseholdWorkspaceStore`'s lock serializes the file and
/// workspace work itself.
@MainActor
final class ReloadCoalescer {
    enum Kind { case local, cloudKit }

    private(set) var isRunning = false
    private var pending: Kind?
    /// A follow-up was handed to `rerun` and hasn't started yet.
    private var followUpQueued = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Runs the follow-up request after a run that dropped one.
    var rerun: (@MainActor (Kind) async -> Void)?

    /// Runs `operation`, or, while another run is in progress, remembers
    /// `kind` for afterward and returns nil.
    func run<T>(_ kind: Kind, _ operation: @MainActor () async -> T) async -> T? {
        guard !isRunning else {
            if kind == .cloudKit || pending == nil { pending = kind }
            return nil
        }
        isRunning = true
        followUpQueued = false
        defer { finish() }
        return await operation()
    }

    /// Returns once no run is in progress or queued to follow.
    func waitUntilIdle() async {
        while isRunning || followUpQueued {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    private func finish() {
        isRunning = false
        if let next = pending, let rerun {
            pending = nil
            followUpQueued = true
            Task { @MainActor in await rerun(next) }
            return
        }
        pending = nil
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0.resume() }
    }
}
