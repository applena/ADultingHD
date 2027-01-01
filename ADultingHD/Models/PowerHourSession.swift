import Foundation

/// A Power Hour run over a fixed snapshot of task IDs, taken when the
/// session starts. Completing a task removes it from the live "due today"
/// list, so the session must not index into that list; it tracks which IDs
/// are finished instead. Pure value type: no clock reads, no I/O.
struct PowerHourSession: Equatable {
    let taskIDs: [UUID]
    let startedAt: Date
    private(set) var completedIDs: [UUID] = []
    private(set) var skippedIDs: [UUID] = []
    /// Set when the user ends the session before going through every task.
    private(set) var endedEarly = false
    /// When the last task was handled or the session was ended.
    private(set) var finishedAt: Date?

    init(taskIDs: [UUID], startedAt: Date) {
        // Keep the first occurrence of each ID, in order.
        var seen = Set<UUID>()
        self.taskIDs = taskIDs.filter { seen.insert($0).inserted }
        self.startedAt = startedAt
    }

    /// The first task not yet completed or skipped, or `nil` once the
    /// session is over.
    var currentID: UUID? {
        guard !endedEarly else { return nil }
        return taskIDs.first { !completedIDs.contains($0) && !skippedIDs.contains($0) }
    }

    var isFinished: Bool { currentID == nil }

    /// 1-based position of the current task, for "Task 2 of 4".
    var position: Int { min(handledCount + 1, taskIDs.count) }

    var handledCount: Int { completedIDs.count + skippedIDs.count }

    mutating func complete(_ id: UUID, at now: Date) {
        guard id == currentID else { return }
        completedIDs.append(id)
        markFinishedIfDone(at: now)
    }

    mutating func skip(_ id: UUID, at now: Date) {
        guard id == currentID else { return }
        skippedIDs.append(id)
        markFinishedIfDone(at: now)
    }

    /// Skips every current task that `isLive` says was deleted elsewhere,
    /// since none of them can be shown. Stops at the first live task or when
    /// the session is over.
    mutating func skipDeletedRun(isLive: (UUID) -> Bool, at now: Date) {
        while let id = currentID, !isLive(id) {
            skip(id, at: now)
        }
    }

    mutating func end(at now: Date) {
        endedEarly = true
        markFinishedIfDone(at: now)
    }

    /// Seconds from the start to `now`, or to the finish once finished.
    func elapsedSeconds(at now: Date) -> Int {
        max(0, Int((finishedAt ?? now).timeIntervalSince(startedAt)))
    }

    private mutating func markFinishedIfDone(at now: Date) {
        if isFinished && finishedAt == nil { finishedAt = now }
    }
}
