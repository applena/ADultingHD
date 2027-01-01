import SwiftUI
import Vision
import XCTest
@testable import ADultingHD

/// Hosts the real view in a window: the deleted chore is noticed by the
/// view's own observers, which the session's unit tests can't cover.
@MainActor
final class PowerHourViewTests: XCTestCase {
    private func chore(_ name: String) -> HouseholdTask {
        HouseholdTask(
            id: UUID(), name: name, description: "", room: nil,
            frequency: .unscheduled, estimatedMinutes: 5, difficulty: .easy, supplies: [], isActive: true
        )
    }

    func testDeletingTheChoreOnScreenShowsTheNextOneThenTheSummary() async throws {
        let control = HostWindow(Text("Sweep porch").font(.title.bold()))
        defer { control.close() }
        do {
            try await control.waitForText("Sweep porch", timeout: 5)
        } catch is TextNotFound {
            throw XCTSkip("This machine can't read text off a hosted view")
        }

        let store = DataStore.isolated(store: TaskStore(directory: try temporaryDirectory()))
        let first = chore("Sweep porch")
        let second = chore("Wipe counters")
        store.tasks = [first, second]
        let window = HostWindow(PowerHourView(tasks: [first, second]).environment(store))
        defer { window.close() }

        try await window.waitForText("Sweep porch")

        store.tasks = [second]
        try await window.waitForText("Wipe counters")
        XCTAssertFalse(try window.texts().contains("Sweep porch"))

        store.tasks = []
        try await window.waitForText("All done!")
    }
}

private struct TextNotFound: Error {
    let text: String
    let onScreen: [String]
}

/// A view on screen in the test host, read from its pixels: SwiftUI
/// only builds an accessibility tree while an assistive client is running.
@MainActor
private final class HostWindow {
    #if os(macOS)
    private let window: NSWindow

    init(_ view: some View) {
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 800),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
    }

    func close() { window.close() }

    private var image: CGImage? {
        guard let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.cgImage
    }
    #else
    private let window: UIWindow

    init(_ view: some View) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }

    private var image: CGImage? {
        UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }.cgImage
    }
    #endif

    func texts() throws -> Set<String> {
        guard let image else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return Set((request.results ?? []).compactMap { $0.topCandidates(1).first?.string })
    }

    func waitForText(_ text: String, timeout: TimeInterval = 15) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if try texts().contains(text) { return }
            try await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        throw TextNotFound(text: text, onScreen: try texts().sorted())
    }
}
