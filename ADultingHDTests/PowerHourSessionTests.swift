import XCTest
@testable import ADultingHD

final class PowerHourSessionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func session(_ count: Int) -> (PowerHourSession, [UUID]) {
        let ids = (0..<count).map { _ in UUID() }
        return (PowerHourSession(taskIDs: ids, startedAt: start), ids)
    }

    func testCompletingEachTaskPresentsAllInOrder() {
        for count in [1, 2, 4] {
            var (s, ids) = session(count)
            var presented: [UUID] = []
            while let id = s.currentID {
                presented.append(id)
                XCTAssertEqual(s.position, presented.count)
                XCTAssertFalse(s.isFinished)
                s.complete(id, at: start)
            }
            XCTAssertEqual(presented, ids, "count \(count)")
            XCTAssertEqual(s.completedIDs, ids)
            XCTAssertTrue(s.isFinished)
        }
    }

    func testSkipAdvancesWithoutCompleting() {
        for count in [1, 2, 4] {
            var (s, ids) = session(count)
            s.skip(ids[0], at: start)
            XCTAssertEqual(s.currentID, count > 1 ? ids[1] : nil)
            XCTAssertEqual(s.skippedIDs, [ids[0]])
            XCTAssertTrue(s.completedIDs.isEmpty)
            while let id = s.currentID { s.complete(id, at: start) }
            XCTAssertEqual(s.completedIDs, Array(ids.dropFirst()))
        }
    }

    func testEndingEarlyFinishesSession() {
        var (s, ids) = session(4)
        s.complete(ids[0], at: start)
        s.end(at: start.addingTimeInterval(60))
        XCTAssertTrue(s.isFinished)
        XCTAssertNil(s.currentID)
        XCTAssertEqual(s.completedIDs, [ids[0]])
        // The clock stops when the session ends.
        XCTAssertEqual(s.elapsedSeconds(at: start.addingTimeInterval(500)), 60)
    }

    func testDoubleCompleteRecordsOnce() {
        var (s, ids) = session(2)
        s.complete(ids[0], at: start)
        s.complete(ids[0], at: start) // stale tap after advancing: ignored
        XCTAssertEqual(s.completedIDs, [ids[0]])
        XCTAssertEqual(s.currentID, ids[1])
    }

    func testDuplicateIDsAreCollapsed() {
        let id = UUID()
        let s = PowerHourSession(taskIDs: [id, id], startedAt: start)
        XCTAssertEqual(s.taskIDs, [id])
    }

    func testElapsedTimeComesFromStartDate() {
        let (s, _) = session(1)
        XCTAssertEqual(s.elapsedSeconds(at: start.addingTimeInterval(125)), 125)
        XCTAssertEqual(s.elapsedSeconds(at: start.addingTimeInterval(-5)), 0)
    }
}
