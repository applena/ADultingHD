import Foundation
import os

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "CloudPathProbe")

/// iCloud Drive can hold a `stat` inside its container for minutes while it
/// builds its first index of a large Drive: the file provider blocks until the
/// folder has been listed. Reached from `TaskStore`, that stall kept launch on
/// "Loading your adventure…" indefinitely.
///
/// The first touch of each iCloud folder runs on a background thread with
/// `timeout`. If it has not returned by then, the folder counts as unavailable
/// (callers fall back to their local copy) and is not touched again until the
/// stuck call returns, at which point `onRecover` asks for a reload. A folder
/// that answered once stays ready: this guards the first listing, not every
/// later read.
final class CloudPathProbe: Sendable {
    private enum Phase { case probing, stalled, ready }

    private let phases = OSAllocatedUnfairLock(initialState: [String: Phase]())
    private let timeout: DispatchTimeInterval
    private let touch: @Sendable (URL) -> Void
    private let onRecover: @Sendable () -> Void

    init(
        timeout: DispatchTimeInterval = .seconds(2),
        touch: @escaping @Sendable (URL) -> Void = { _ = FileManager.default.fileExists(atPath: $0.path) },
        onRecover: @escaping @Sendable () -> Void
    ) {
        self.timeout = timeout
        self.touch = touch
        self.onRecover = onRecover
    }

    /// Whether `url`'s folder answers. Waits up to `timeout` the first time a
    /// folder is seen; afterwards it answers at once.
    func isReady(_ url: URL) -> Bool {
        let folder = url.deletingLastPathComponent().path
        let phase = phases.withLock { phases in
            defer { if phases[folder] == nil { phases[folder] = .probing } }
            return phases[folder]
        }
        switch phase {
        case .ready: return true
        case .probing, .stalled: return false
        case nil: break
        }

        let finished = DispatchSemaphore(value: 0)
        // The caller waits for this, and a semaphore passes on no priority: at
        // a lower one, a busy device would look like a stalled iCloud.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            touch(url)
            let wasStalled = phases.withLock { $0.updateValue(.ready, forKey: folder) == .stalled }
            finished.signal()
            if wasStalled {
                logger.info("☁️ iCloud folder answered after a stall; reloading")
                onRecover()
            }
        }
        if finished.wait(timeout: .now() + timeout) == .success { return true }
        // The touch may have finished between the wait and this lock.
        let answered = phases.withLock { phases in
            if phases[folder] == .ready { return true }
            phases[folder] = .stalled
            return false
        }
        if !answered { logger.error("☁️ iCloud folder is not answering; using local copies until it does") }
        return answered
    }
}
