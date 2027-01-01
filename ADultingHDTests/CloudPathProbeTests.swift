import XCTest
@testable import ADultingHD

/// A stalled iCloud Drive must not hold launch: storage falls back to the
/// local copies and reloads once iCloud answers.
final class CloudPathProbeTests: XCTestCase {
    /// Touches block until `release()`, like iCloud Drive indexing; from then
    /// on every folder answers.
    private final class Stall: Sendable {
        private let gate = DispatchSemaphore(value: 0)
        let recovered = XCTestExpectation(description: "iCloud answered")
        func touch(_: URL) {
            gate.wait()
            gate.signal()
        }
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
        await fulfillment(of: [stall.recovered], timeout: 10)
        XCTAssertTrue(probe.isReady(file))
    }

    func testAnAnsweringFolderIsReadyWithoutARecoveryReload() {
        let reloaded = expectation(description: "reload")
        reloaded.isInverted = true
        let probe = CloudPathProbe(timeout: .seconds(10), touch: { _ in }, onRecover: { reloaded.fulfill() })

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

    /// Reset must not report success with the synced copies still in iCloud.
    @MainActor
    func testResetWaitsForAStalledICloudInsteadOfLeavingItsCopies() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let index = TestFixtures.householdIndex(named: "Home")
        await TaskStore(directory: local, cloudDirectory: cloud).saveHouseholdIndex(index)
        let files = [local, cloud].map { $0.appendingPathComponent("households.json").path }

        let stall = Stall()
        let sync = CloudKitSync(owned: FakeRecordDatabase(), joined: FakeRecordDatabase(), zoneCacheDirectory: nil)
        sync.isAvailable = false
        let app = DataStore.isolated(
            store: TaskStore(directory: local, cloudDirectory: cloud, cloudProbe: stalledProbe(stall)), ckSync: sync
        )
        await app.load()
        do {
            try await app.resetAll()
            XCTFail("Reset reported success while iCloud was not answering")
        } catch {}
        for file in files { XCTAssertTrue(FileManager.default.fileExists(atPath: file), "Nothing is deleted yet") }
        XCTAssertEqual(app.activeHouseholdId, index.activeHouseholdId)

        stall.release()
        await fulfillment(of: [stall.recovered], timeout: 10)
        try await app.resetAll()
        let left = try Data(contentsOf: cloud.appendingPathComponent("households.json"))
        XCTAssertFalse(String(decoding: left, as: UTF8.self).contains("\"Home\""))
    }

    /// Leaving a household can't wait for iCloud, so its synced files are
    /// erased by the reload that follows once iCloud answers.
    @MainActor
    func testAHouseholdRemovedWhileICloudIsStalledIsErasedOnceItAnswers() async throws {
        let root = try temporaryDirectory()
        let local = root.appendingPathComponent("local")
        let cloud = root.appendingPathComponent("cloud")
        let index = TestFixtures.householdIndex(named: "Home")
        let home = index.activeHouseholdId
        let before = TaskStore(directory: local, cloudDirectory: cloud)
        await before.saveHouseholdIndex(index)
        await before.saveTasks([], for: home, mirror: .all)
        let synced = cloud.appendingPathComponent("households/\(home.uuidString)").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: synced))

        let stall = Stall()
        let sync = CloudKitSync(owned: FakeRecordDatabase(), joined: FakeRecordDatabase(), zoneCacheDirectory: nil)
        sync.isAvailable = false
        let app = DataStore.isolated(
            store: TaskStore(directory: local, cloudDirectory: cloud, cloudProbe: stalledProbe(stall)), ckSync: sync
        )
        await app.load()
        try await app.deleteHousehold(home)
        XCTAssertTrue(FileManager.default.fileExists(atPath: synced), "iCloud is still stalled")

        stall.release()
        await fulfillment(of: [stall.recovered], timeout: 10)
        // Each folder is probed on its own, and the app reloads whenever one
        // that was late answers.
        for _ in 0..<500 where FileManager.default.fileExists(atPath: synced) {
            await app.load()
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: synced))
        XCTAssertFalse(app.listHouseholds().contains { $0.id == home })
    }
}
