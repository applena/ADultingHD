import XCTest
@testable import ADultingHD

@MainActor
final class ReloadCoalescerTests: XCTestCase {
    func testRequestsDuringARunCollapseIntoOneFollowUpAndCloudKitWins() async {
        let coalescer = ReloadCoalescer()
        var reruns: [ReloadCoalescer.Kind] = []
        let rerunDone = expectation(description: "follow-up ran")
        coalescer.rerun = { kind in
            reruns.append(kind)
            rerunDone.fulfill()
        }

        let result = await coalescer.run(.local) { () -> Int in
            let local = await coalescer.run(.local) { 1 }
            let pull = await coalescer.run(.cloudKit) { 2 }
            let laterLocal = await coalescer.run(.local) { 3 }
            XCTAssertNil(local)
            XCTAssertNil(pull)
            XCTAssertNil(laterLocal)
            return 0
        }

        XCTAssertEqual(result, 0)
        await fulfillment(of: [rerunDone], timeout: 1)
        XCTAssertEqual(reruns, [.cloudKit])
    }

    func testWaitUntilIdleReturnsOnceTheRunEnds() async {
        let coalescer = ReloadCoalescer()
        await coalescer.waitUntilIdle()

        var finished = false
        let run = Task { @MainActor in
            await coalescer.run(.local) {
                for _ in 0..<5 { await Task.yield() }
                finished = true
            }
        }
        while !coalescer.isRunning && !finished { await Task.yield() }
        await coalescer.waitUntilIdle()
        XCTAssertTrue(finished)
        await run.value
    }

    func testWaitUntilIdleAlsoWaitsForAQueuedFollowUp() async {
        let coalescer = ReloadCoalescer()
        var followUpRan = false
        coalescer.rerun = { _ in
            await coalescer.run(.local) { followUpRan = true }
        }
        await coalescer.run(.local) {
            _ = await coalescer.run(.local) {}
        }
        await coalescer.waitUntilIdle()
        XCTAssertTrue(followUpRan)
    }
}
