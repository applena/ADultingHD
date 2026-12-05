import XCTest
@testable import ADultingHD

/// A stalled iCloud Drive must not hold launch: storage falls back to the
/// local copies and reloads once iCloud answers.
final class CloudPathProbeTests: XCTestCase {
    /// A touch that blocks until `release()`, like iCloud Drive indexing.
    private final class Stall: Sendable {
        private let gate = DispatchSemaphore(value: 0)
        let recovered = XCTestExpectation(description: "iCloud answered")
        func touch(_: URL) { gate.wait() }
        func release() { gate.signal() }
    }

    private func stalledProbe(_ stall: Stall) -> CloudPathProbe {
        CloudPathProbe(timeout: .milliseconds(50), touch: { stall.touch($0) }, onRecover: { stall.recovered.fulfill() })
    }

    func testAStalledFolderIsUnavailableUntilItAnswersThenReloads() async {
        let stall = Stall()
        let probe = stalledProbe(stall)
        let file = URL(fileURLWithPath: "/cloud/Documents/households.json")

        XCTAssertFalse(probe.isReady(file))
        XCTAssertFalse(probe.isReady(file.deletingLastPathComponent().appendingPathComponent("profile.json")),
                       "A folder still stalled answers at once instead of waiting again")

        stall.release()
        await fulfillment(of: [stall.recovered], timeout: 2)
        XCTAssertTrue(probe.isReady(file))
    }

    func testAnAnsweringFolderIsReadyWithoutARecoveryReload() {
        let reloaded = expectation(description: "reload")
        reloaded.isInverted = true
        let probe = CloudPathProbe(timeout: .seconds(2), touch: { _ in }, onRecover: { reloaded.fulfill() })

        XCTAssertTrue(probe.isReady(URL(fileURLWithPath: "/cloud/a.json")))
        XCTAssertTrue(probe.isReady(URL(fileURLWithPath: "/cloud/b.json")))
        wait(for: [reloaded], timeout: 0.2)
    }

    func testAStalledICloudLoadsTheLocalCopy() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let index = TestFixtures.householdIndex(named: "Home")
        await TaskStore(directory: local, cloudDirectory: cloud).saveHouseholdIndex(index)

        let stall = Stall()
        addTeardownBlock { stall.release() }
        let store = TaskStore(directory: local, cloudDirectory: cloud, cloudProbe: stalledProbe(stall))
        let loaded = await store.loadHouseholdIndex()

        XCTAssertEqual(loaded?.activeHouseholdId, index.activeHouseholdId)
    }

    func testAFreshInstallStillWaitsToReconcileWhileICloudIsStalled() async throws {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("cloud")
        let stall = Stall()
        addTeardownBlock { stall.release() }
        let store = TaskStore(directory: root.appendingPathComponent("local"), cloudDirectory: cloud,
                              cloudProbe: stalledProbe(stall))

        await store.saveBootstrapHouseholdIndex(TestFixtures.householdIndex(named: "Bootstrap"))

        let waiting = await store.isAwaitingCloudReconciliation
        XCTAssertTrue(waiting, "iCloud may hold the user's index; the bootstrap must not replace it later")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("households.json").path))
    }
}
