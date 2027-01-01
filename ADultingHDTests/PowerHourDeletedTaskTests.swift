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

    func testDeletingTheChoreOnScreenMovesToTheNext() {
        var (s, ids) = session(3)
        s.skipDeletedRun(isLive: [ids[1], ids[2]].contains, at: start)
        XCTAssertEqual(s.currentID, ids[1])
        XCTAssertEqual(s.skippedIDs, [ids[0]])
    }

    func testDeletingTheLastChoreReachesTheSummary() {
        var (s, ids) = session(2)
        s.complete(ids[0], at: start)
        s.skipDeletedRun(isLive: [ids[0]].contains, at: start)
        XCTAssertTrue(s.isFinished)
        XCTAssertEqual(s.completedIDs, [ids[0]])
        XCTAssertEqual(s.skippedIDs, [ids[1]])
    }

    func testLongRunOfDeletedChoresIsSkippedInOneCall() {
        var (s, ids) = session(50)
        s.skipDeletedRun(isLive: { $0 == ids[49] }, at: start)
        XCTAssertEqual(s.currentID, ids[49])
        XCTAssertEqual(s.skippedIDs, Array(ids.prefix(49)))
    }

    func testLaterDeletedChoreIsSkippedWhenItsTurnComes() {
        var (s, ids) = session(3)
        let live = Set([ids[0], ids[2]])
        s.skipDeletedRun(isLive: live.contains, at: start)
        XCTAssertEqual(s.currentID, ids[0], "a live chore is not skipped")
        s.complete(ids[0], at: start)
        s.skipDeletedRun(isLive: live.contains, at: start)
        XCTAssertEqual(s.currentID, ids[2])
        XCTAssertEqual(s.skippedIDs, [ids[1]])
    }

    func testLiveChoreIsNeverSkipped() {
        var (s, ids) = session(2)
        s.skipDeletedRun(isLive: Set(ids).contains, at: start)
        XCTAssertEqual(s.currentID, ids[0])
        XCTAssertTrue(s.skippedIDs.isEmpty)
    }

    func testFinishedSessionIgnoresDeletion() {
        var (s, _) = session(1)
        s.end(at: start)
        s.skipDeletedRun(isLive: [].contains, at: start)
        XCTAssertTrue(s.skippedIDs.isEmpty)
        XCTAssertTrue(s.isFinished)
    }
}
