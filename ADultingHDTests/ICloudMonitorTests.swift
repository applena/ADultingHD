import XCTest
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif
@testable import ADultingHD

@MainActor
final class ICloudMonitorTests: XCTestCase {

    private final class FakeMetadataQuery: MetadataQuerying, @unchecked Sendable {
        var operationQueue: OperationQueue?
        var searchScopes: [Any] = []
        var predicate: NSPredicate?
        var results: [Any] = []

        private let lock = NSLock()
        private let startResult: Bool
        private let blockStartUntil: DispatchSemaphore?
        private let onStartEntered: (@Sendable () -> Void)?
        private let onStartFinished: (@Sendable () -> Void)?
        private let onStop: (@Sendable () -> Void)?

        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var startRanOnMainThread: Bool?
        private(set) var startQueue: OperationQueue?
        private(set) var stopRanOnMainThread: Bool?
        private(set) var stopQueue: OperationQueue?
        private(set) var startGateTimedOut = false
        private(set) var updateToggleEvents: [(name: String, isMainThread: Bool, onQueryQueue: Bool)] = []

        init(
            startResult: Bool = true,
            blockStartUntil: DispatchSemaphore? = nil,
            onStartEntered: (@Sendable () -> Void)? = nil,
            onStartFinished: (@Sendable () -> Void)? = nil,
            onStop: (@Sendable () -> Void)? = nil
        ) {
            self.startResult = startResult
            self.blockStartUntil = blockStartUntil
            self.onStartEntered = onStartEntered
            self.onStartFinished = onStartFinished
            self.onStop = onStop
        }

        func start() -> Bool {
            let isMain = Thread.isMainThread
            let currentQueue = OperationQueue.current
            lock.withLock {
                startCount += 1
                startRanOnMainThread = isMain
                startQueue = currentQueue
            }
            onStartEntered?()
            if let blockStartUntil {
                let timedOut = blockStartUntil.wait(timeout: .now() + 2.0) == .timedOut
                lock.withLock { startGateTimedOut = timedOut }
            }
            onStartFinished?()
            return startResult
        }

        func stop() {
            let isMain = Thread.isMainThread
            let currentQueue = OperationQueue.current
            lock.withLock {
                stopCount += 1
                stopRanOnMainThread = isMain
                stopQueue = currentQueue
            }
            onStop?()
        }

        func disableUpdates() {
            let isMain = Thread.isMainThread
            let onQueue = OperationQueue.current === operationQueue
            lock.withLock {
                updateToggleEvents.append(("disable", isMain, onQueue))
            }
        }

        func enableUpdates() {
            let isMain = Thread.isMainThread
            let onQueue = OperationQueue.current === operationQueue
            lock.withLock {
                updateToggleEvents.append(("enable", isMain, onQueue))
            }
        }
    }

    func testStartReturnsEarlyDuringUnitTests() {
        let queryCreated = expectation(description: "query must not be created during unit tests")
        queryCreated.isInverted = true
        let availabilityChecked = expectation(description: "iCloud availability must not be checked during unit tests")
        availabilityChecked.isInverted = true

        let monitor = ICloudMonitor(
            queryFactory: {
                queryCreated.fulfill()
                return FakeMetadataQuery()
            },
            checkICloudAvailability: {
                availabilityChecked.fulfill()
                return false
            },
            notificationCenter: NotificationCenter()
        )
        defer { monitor.stop() }

        monitor.start()

        wait(for: [queryCreated, availabilityChecked], timeout: 0.2)
    }

    func testStartRunsQueryOffMainThreadOnSerialQueueWithoutBlockingMain() {
        let gate = DispatchSemaphore(value: 0)
        let startEntered = expectation(description: "query.start() entered")
        let startFinished = expectation(description: "query.start() finished")
        let query = FakeMetadataQuery(
            blockStartUntil: gate,
            onStartEntered: { startEntered.fulfill() },
            onStartFinished: { startFinished.fulfill() }
        )

        let factoryCalls = OSAllocatedUnfairLock(initialState: 0)
        let monitor = ICloudMonitor(
            isRunningUnitTests: { false },
            queryFactory: {
                factoryCalls.withLock { $0 += 1 }
                return query
            },
            checkICloudAvailability: { false },
            notificationCenter: NotificationCenter(),
            debounceInterval: 0.05
        )
        defer { monitor.stop() }

        // Even while query.start() is blocked on the semaphore, start() must
        // return immediately on the main thread so app startup can continue.
        monitor.start()
        // Calling start() a second time is a no-op.
        monitor.start()

        wait(for: [startEntered], timeout: 2.0)
        gate.signal()
        wait(for: [startFinished], timeout: 2.0)

        XCTAssertEqual(factoryCalls.withLock { $0 }, 1)
        XCTAssertEqual(query.startCount, 1)
        XCTAssertFalse(query.startGateTimedOut)
        XCTAssertEqual(query.startRanOnMainThread, false)
        XCTAssertNotNil(query.operationQueue)
        XCTAssertFalse(query.operationQueue === OperationQueue.main)
        XCTAssertEqual(query.operationQueue?.maxConcurrentOperationCount, 1)
        XCTAssertTrue(query.startQueue === query.operationQueue)
    }

    func testInitialGatherPostsGatherNotificationBeforeReload() {
        let center = NotificationCenter()
        let startFinished = expectation(description: "query.start() finished")
        let query = FakeMetadataQuery(onStartFinished: { startFinished.fulfill() })

        let gatherReceived = expectation(description: "initial gather notification")
        let syncReceived = expectation(description: "dataDidSync notification")
        let recorded = OSAllocatedUnfairLock(initialState: [(name: Notification.Name, isMainThread: Bool)]())

        let gatherObserver = center.addObserver(
            forName: .iCloudInitialGatherDidFinish,
            object: nil,
            queue: nil
        ) { _ in
            let isMain = Thread.isMainThread
            recorded.withLock { $0.append((.iCloudInitialGatherDidFinish, isMain)) }
            gatherReceived.fulfill()
        }
        let syncObserver = center.addObserver(
            forName: .dataDidSync,
            object: nil,
            queue: nil
        ) { _ in
            let isMain = Thread.isMainThread
            recorded.withLock { $0.append((.dataDidSync, isMain)) }
            syncReceived.fulfill()
        }
        defer {
            center.removeObserver(gatherObserver)
            center.removeObserver(syncObserver)
        }

        let monitor = ICloudMonitor(
            isRunningUnitTests: { false },
            queryFactory: { query },
            checkICloudAvailability: { false },
            notificationCenter: center,
            debounceInterval: 0.05
        )
        defer { monitor.stop() }

        monitor.start()
        wait(for: [startFinished], timeout: 2.0)

        query.operationQueue?.addOperation {
            center.post(name: .NSMetadataQueryDidFinishGathering, object: query)
        }

        wait(for: [gatherReceived, syncReceived], timeout: 2.0)

        let events = recorded.withLock { $0 }
        XCTAssertEqual(events.map(\.name), [.iCloudInitialGatherDidFinish, .dataDidSync])
        XCTAssertEqual(events.map(\.isMainThread), [true, true])
        XCTAssertEqual(query.updateToggleEvents.map(\.name), ["disable", "enable"])
        XCTAssertTrue(query.updateToggleEvents.allSatisfy { !$0.isMainThread && $0.onQueryQueue })
    }

    func testQueryUpdateTriggersReload() {
        let center = NotificationCenter()
        let startFinished = expectation(description: "query.start() finished")
        let query = FakeMetadataQuery(onStartFinished: { startFinished.fulfill() })

        let gatherNotPosted = expectation(description: "initial gather must not be posted on update")
        gatherNotPosted.isInverted = true
        let syncReceived = expectation(description: "dataDidSync notification")
        let syncOnMainThread = OSAllocatedUnfairLock(initialState: false)

        let gatherObserver = center.addObserver(
            forName: .iCloudInitialGatherDidFinish,
            object: nil,
            queue: nil
        ) { _ in
            gatherNotPosted.fulfill()
        }
        let syncObserver = center.addObserver(
            forName: .dataDidSync,
            object: nil,
            queue: nil
        ) { _ in
            let isMain = Thread.isMainThread
            syncOnMainThread.withLock { $0 = isMain }
            syncReceived.fulfill()
        }
        defer {
            center.removeObserver(gatherObserver)
            center.removeObserver(syncObserver)
        }

        let monitor = ICloudMonitor(
            isRunningUnitTests: { false },
            queryFactory: { query },
            checkICloudAvailability: { false },
            notificationCenter: center,
            debounceInterval: 0.05
        )
        defer { monitor.stop() }

        monitor.start()
        wait(for: [startFinished], timeout: 2.0)

        query.operationQueue?.addOperation {
            center.post(name: .NSMetadataQueryDidUpdate, object: query)
        }

        wait(for: [syncReceived], timeout: 2.0)
        wait(for: [gatherNotPosted], timeout: 0.1)
        XCTAssertTrue(syncOnMainThread.withLock { $0 })
    }

    func testReleasingStartedMonitorWithoutStopTearsDownQueryOnQueue() {
        let center = NotificationCenter()
        let startFinished = expectation(description: "query.start() finished")
        let stopFinished = expectation(description: "query.stop() called on teardown")
        let query = FakeMetadataQuery(
            onStartFinished: { startFinished.fulfill() },
            onStop: { stopFinished.fulfill() }
        )

        var monitor: ICloudMonitor? = ICloudMonitor(
            isRunningUnitTests: { false },
            queryFactory: { query },
            checkICloudAvailability: { false },
            notificationCenter: center,
            debounceInterval: 0.05
        )
        monitor?.start()
        wait(for: [startFinished], timeout: 2.0)

        // Release without calling stop(); teardown must still run on the query queue.
        monitor = nil
        wait(for: [stopFinished], timeout: 2.0)

        XCTAssertEqual(query.stopCount, 1)
        XCTAssertEqual(query.stopRanOnMainThread, false)
        XCTAssertTrue(query.stopQueue === query.operationQueue)
    }

    func testFailedQueryStartResetsStateSoSubsequentStartCanRetry() async {
        let center = NotificationCenter()
        let firstFinished = expectation(description: "first query.start() finished")
        let secondFinished = expectation(description: "second query.start() finished")
        let firstQuery = FakeMetadataQuery(startResult: false, onStartFinished: { firstFinished.fulfill() })
        let secondQuery = FakeMetadataQuery(startResult: true, onStartFinished: { secondFinished.fulfill() })

        let attempt = OSAllocatedUnfairLock(initialState: 0)
        let monitor = ICloudMonitor(
            isRunningUnitTests: { false },
            queryFactory: {
                let current = attempt.withLock { count -> Int in
                    count += 1
                    return count
                }
                return current == 1 ? firstQuery : secondQuery
            },
            checkICloudAvailability: { false },
            notificationCenter: center,
            debounceInterval: 0.05
        )
        defer { monitor.stop() }

        monitor.start()
        await fulfillment(of: [firstFinished], timeout: 2.0)

        // Wait deterministically for the MainActor failure callback to clear the
        // failed query session before retrying start().
        let deadline = Date().addingTimeInterval(2.0)
        while monitor.isQueryActive && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(monitor.isQueryActive)

        monitor.start()
        await fulfillment(of: [secondFinished], timeout: 2.0)

        XCTAssertEqual(firstQuery.startCount, 1)
        XCTAssertEqual(secondQuery.startCount, 1)
    }

    func testForegroundRestartsFailedMetadataQueryAndDeliversUpdates() async {
        let center = NotificationCenter()
        let firstFinished = expectation(description: "first query.start() finished")
        let secondFinished = expectation(description: "replacement query.start() finished")
        let firstQuery = FakeMetadataQuery(startResult: false, onStartFinished: { firstFinished.fulfill() })
        let secondQuery = FakeMetadataQuery(startResult: true, onStartFinished: { secondFinished.fulfill() })

        let attempt = OSAllocatedUnfairLock(initialState: 0)
        let monitor = ICloudMonitor(
            isRunningUnitTests: { false },
            queryFactory: {
                let current = attempt.withLock { count -> Int in
                    count += 1
                    return count
                }
                return current == 1 ? firstQuery : secondQuery
            },
            checkICloudAvailability: { false },
            notificationCenter: center,
            debounceInterval: 0.05
        )
        defer { monitor.stop() }

        monitor.start()
        await fulfillment(of: [firstFinished], timeout: 2.0)

        let deadline = Date().addingTimeInterval(2.0)
        while monitor.isQueryActive && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(monitor.isQueryActive)

        #if os(iOS)
        let foregroundNotification = UIApplication.willEnterForegroundNotification
        #else
        let foregroundNotification = NSApplication.willBecomeActiveNotification
        #endif
        let foregroundSyncReceived = expectation(description: "proactive foreground reload fires")
        let foregroundSyncObserver = center.addObserver(forName: .dataDidSync, object: nil, queue: nil) { _ in
            foregroundSyncReceived.fulfill()
        }
        center.post(name: foregroundNotification, object: nil)
        await fulfillment(of: [secondFinished, foregroundSyncReceived], timeout: 2.0)
        center.removeObserver(foregroundSyncObserver)

        let updateSyncReceived = expectation(description: "replacement query update triggers reload")
        let syncObserver = center.addObserver(forName: .dataDidSync, object: nil, queue: nil) { _ in
            updateSyncReceived.fulfill()
        }
        defer { center.removeObserver(syncObserver) }

        secondQuery.operationQueue?.addOperation {
            center.post(name: .NSMetadataQueryDidUpdate, object: secondQuery)
        }

        await fulfillment(of: [updateSyncReceived], timeout: 2.0)
        XCTAssertEqual(firstQuery.startCount, 1)
        XCTAssertEqual(secondQuery.startCount, 1)
    }
}
