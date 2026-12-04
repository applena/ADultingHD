import Foundation
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

private let logger = Logger(subsystem: "net.shadowpuppet.ADultingHD", category: "ICloudMonitor")

extension Notification.Name {
    static let dataDidSync = Notification.Name("dataDidSync")
    /// iCloud has reported which files exist (including undownloaded ones).
    static let iCloudInitialGatherDidFinish = Notification.Name("iCloudInitialGatherDidFinish")
}

enum CloudConfig {
    static let containerID = "iCloud.net.shadowpuppet.ADultingHD"
}

/// Watches for iCloud file changes and triggers a reload when the remote files update.
@MainActor @Observable
final class ICloudMonitor {
    static let shared = ICloudMonitor()

    private var query: NSMetadataQuery?
    private var debounceTask: Task<Void, Never>?
    private var lastWriteDate = Date.distantPast

    private let debounceInterval: TimeInterval = 2.0
    private let writeSuppressionWindow: TimeInterval = 5.0

    private(set) var isICloud = false

    private init() {}

    /// Apple says not to resolve the ubiquity container on the main thread:
    /// the first call can block while the container is set up.
    private func refreshICloudAvailability() {
        Task {
            isICloud = await Task.detached {
                FileManager.default.url(forUbiquityContainerIdentifier: CloudConfig.containerID) != nil
            }.value
        }
    }

    func start() {
        guard query == nil else { return }

        refreshICloudAvailability()

        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        q.predicate = NSPredicate(format: "%K LIKE '*.json'", NSMetadataItemFSNameKey)

        NotificationCenter.default.addObserver(
            self, selector: #selector(queryDidFinishGathering),
            name: .NSMetadataQueryDidFinishGathering, object: q
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(queryDidUpdate),
            name: .NSMetadataQueryDidUpdate, object: q
        )
        #if os(iOS)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil
        )
        #else
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterForeground),
            name: NSApplication.willBecomeActiveNotification, object: nil
        )
        #endif

        q.start()
        query = q
        logger.info("☁️ iCloud monitor started, isICloud=\(self.isICloud)")
    }

    func stop() {
        query?.stop()
        query = nil
        debounceTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    func markLocalWrite() {
        lastWriteDate = Date()
    }

    @objc private func queryDidFinishGathering(_ notification: Notification) {
        query?.enableUpdates()
        logger.info("☁️ initial iCloud gather complete")
        // Trigger download for any evicted iCloud placeholders, then schedule a
        // reload — covers fresh installs where files exist in iCloud but haven't
        // been downloaded to this device yet.
        triggerEvictedDownloads()
        NotificationCenter.default.post(name: .iCloudInitialGatherDidFinish, object: nil)
        scheduleReload()
    }

    @objc private func queryDidUpdate(_ notification: Notification) {
        logger.info("☁️ iCloud files changed, scheduling reload")
        scheduleReload()
    }

    @objc private func appDidEnterForeground(_ notification: Notification) {
        logger.info("☁️ app foregrounded — scheduling proactive iCloud sync")
        refreshICloudAvailability()
        scheduleReload()
    }

    /// How much longer a reload must wait so it lands outside the window
    /// after a local write, or nil to reload now.
    nonisolated static func reloadDeferral(sinceLastWrite: TimeInterval, window: TimeInterval) -> TimeInterval? {
        sinceLastWrite > window ? nil : window - sinceLastWrite + 0.1
    }

    private func triggerEvictedDownloads() {
        guard let items = query?.results as? [NSMetadataItem] else { return }
        let fm = FileManager.default
        for item in items {
            let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            guard status == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            let url = URL(fileURLWithPath: path)
            try? fm.startDownloadingUbiquitousItem(at: url)
            logger.info("☁️ triggered download for evicted iCloud file: \(url.lastPathComponent, privacy: .public)")
        }
    }

    private func scheduleReload() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(debounceInterval))
            // A change landing just after our own write may be a genuine
            // remote edit, not our echo: defer it past the window, never drop it.
            while !Task.isCancelled, let wait = Self.reloadDeferral(
                sinceLastWrite: Date().timeIntervalSince(lastWriteDate),
                window: writeSuppressionWindow
            ) {
                logger.info("☁️ deferring reload \(String(format: "%.1f", wait))s past a local write")
                try? await Task.sleep(for: .seconds(wait))
            }
            guard !Task.isCancelled else { return }

            NotificationCenter.default.post(name: .dataDidSync, object: nil)
            logger.info("☁️ remote sync: triggered data reload")
        }
    }
}
