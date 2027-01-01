import XCTest
@testable import ADultingHD

/// Power Hour must keep moving when a chore is deleted on another device
/// while it is on screen, or before its turn comes.
final class PowerHourDeletedTaskTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func session(_ count: Int) -> (PowerHourSession, [UUID]) {
        let ids = (0..<count).map { _ in UUID() }
        return (PowerHourSession(taskIDs: ids, startedAt: start), ids)
    }

    /// Mirrors the view: the session's current task is checked against the live set.
    private func skipDeleted(_ s: inout PowerHourSession, live: Set<UUID>) {
        s.skipDeletedRun(isLive: { live.contains($0) }, at: start)
    }

    func testDeletingTheChoreOnScreenMovesToTheNext() {
        var (s, ids) = session(3)
        skipDeleted(&s, live: [ids[1], ids[2]])
        XCTAssertEqual(s.currentID, ids[1])
        XCTAssertEqual(s.skippedIDs, [ids[0]])
    }

    func testDeletingTheLastChoreReachesTheSummary() {
        var (s, ids) = session(2)
        s.complete(ids[0], at: start)
        skipDeleted(&s, live: [ids[0]])
        XCTAssertTrue(s.isFinished)
        XCTAssertEqual(s.completedIDs, [ids[0]])
        XCTAssertEqual(s.skippedIDs, [ids[1]])
    }

    func testTwoDeletedChoresInARowAreBothSkipped() {
        var (s, ids) = session(3)
        let live: Set<UUID> = [ids[2]]
        skipDeleted(&s, live: live)
        skipDeleted(&s, live: live)
        XCTAssertEqual(s.currentID, ids[2])
        XCTAssertEqual(s.skippedIDs, [ids[0], ids[1]])
    }

    func testLongRunOfDeletedChoresIsSkippedInOneCall() {
        var (s, ids) = session(50)
        s.skipDeletedRun(isLive: { $0 == ids[49] }, at: start)
        XCTAssertEqual(s.currentID, ids[49])
        XCTAssertEqual(s.skippedIDs, Array(ids.prefix(49)))
    }

    func testLaterDeletedChoreIsSkippedWhenItsTurnComes() {
        var (s, ids) = session(3)
        let live: Set<UUID> = [ids[0], ids[2]]
        skipDeleted(&s, live: live)
        XCTAssertEqual(s.currentID, ids[0], "a live chore is not skipped")
        s.complete(ids[0], at: start)
        skipDeleted(&s, live: live)
        XCTAssertEqual(s.currentID, ids[2])
        XCTAssertEqual(s.skippedIDs, [ids[1]])
    }

    func testLiveChoreIsNeverSkipped() {
        var (s, ids) = session(2)
        skipDeleted(&s, live: Set(ids))
        XCTAssertEqual(s.currentID, ids[0])
        XCTAssertTrue(s.skippedIDs.isEmpty)
    }

    func testFinishedSessionIgnoresDeletion() {
        var (s, _) = session(1)
        s.end(at: start)
        skipDeleted(&s, live: [])
        XCTAssertTrue(s.skippedIDs.isEmpty)
        XCTAssertTrue(s.isFinished)
    }
}
