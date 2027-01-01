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

/// Minimal interface over `NSMetadataQuery` so unit tests can verify threading
/// and lifecycle without touching system iCloud.
protocol MetadataQuerying: AnyObject {
    var operationQueue: OperationQueue? { get set }
    var searchScopes: [Any] { get set }
    var predicate: NSPredicate? { get set }
    var results: [Any] { get }
    @discardableResult func start() -> Bool
    func disableUpdates()
    func enableUpdates()
}

extension NSMetadataQuery: MetadataQuerying {}

/// Watches for iCloud file changes and triggers a reload when the remote files update.
@MainActor @Observable
final class ICloudMonitor {
    static let shared = ICloudMonitor()

    private let isRunningUnitTests: () -> Bool
    private let queryFactory: @Sendable () -> any MetadataQuerying
    private let checkICloudAvailability: @Sendable () -> Bool
    private let requestDownload: @Sendable (URL) -> Void
    private let notificationCenter: NotificationCenter
    private let debounceInterval: TimeInterval
    private let writeSuppressionWindow: TimeInterval
    /// Creates, starts and serves the query: `NSMetadataQuery` needs a serial
    /// queue when started off the main thread.
    private let queryQueue: OperationQueue

    /// Touched only on `queryQueue`.
    @ObservationIgnored private nonisolated(unsafe) var query: (any MetadataQuerying)?

    private var isStarted = false
    private var debounceTask: Task<Void, Never>?
    private var lastWriteDate = Date.distantPast

    /// True from the moment a query is requested until it fails to start.
    private(set) var isQueryActive = false
    private(set) var isICloud = false

    init(
        isRunningUnitTests: @escaping () -> Bool = { ProcessInfo.processInfo.isRunningUnitTests },
        queryFactory: @escaping @Sendable () -> any MetadataQuerying = { NSMetadataQuery() },
        checkICloudAvailability: @escaping @Sendable () -> Bool = {
            FileManager.default.url(forUbiquityContainerIdentifier: CloudConfig.containerID) != nil
        },
        requestDownload: @escaping @Sendable (URL) -> Void = {
            try? FileManager.default.startDownloadingUbiquitousItem(at: $0)
        },
        notificationCenter: NotificationCenter = .default,
        debounceInterval: TimeInterval = 2.0,
        writeSuppressionWindow: TimeInterval = 5.0
    ) {
        self.isRunningUnitTests = isRunningUnitTests
        self.queryFactory = queryFactory
        self.checkICloudAvailability = checkICloudAvailability
        self.requestDownload = requestDownload
        self.notificationCenter = notificationCenter
        self.debounceInterval = debounceInterval
        self.writeSuppressionWindow = writeSuppressionWindow
        let queue = OperationQueue()
        queue.name = "net.shadowpuppet.ADultingHD.iCloudMonitor"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.queryQueue = queue
    }

    func start() {
        guard !isRunningUnitTests() else { return }

        if !isStarted {
            isStarted = true
            refreshICloudAvailability()

            #if os(iOS)
            let foregroundNotification = UIApplication.willEnterForegroundNotification
            #else
            let foregroundNotification = NSApplication.willBecomeActiveNotification
            #endif
            notificationCenter.addObserver(
                forName: foregroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.appDidEnterForeground()
                }
            }
        }

        startQueryIfNeeded()
    }

    /// Apple says not to resolve the ubiquity container on the main thread:
    /// the first call can block while the container is set up.
    private func refreshICloudAvailability() {
        let check = checkICloudAvailability
        Task {
            isICloud = await Task.detached { check() }.value
        }
    }

    private func startQueryIfNeeded() {
        guard !isQueryActive else { return }
        isQueryActive = true

        queryQueue.addOperation { [self] in
            let query = queryFactory()
            query.operationQueue = queryQueue
            query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
            query.predicate = NSPredicate(format: "%K LIKE '*.json'", NSMetadataItemFSNameKey)

            let gatherToken = notificationCenter.addObserver(
                forName: .NSMetadataQueryDidFinishGathering,
                object: query,
                queue: queryQueue
            ) { [weak self] _ in
                self?.requestMissingDownloads()
                Task { @MainActor in
                    self?.queryDidFinishGathering()
                }
            }

            let updateToken = notificationCenter.addObserver(
                forName: .NSMetadataQueryDidUpdate,
                object: query,
                queue: queryQueue
            ) { [weak self] _ in
                // A file can be listed only after the initial gather.
                self?.requestMissingDownloads()
                Task { @MainActor in
                    self?.queryDidUpdate()
                }
            }

            // Stored before start() so the gather observer can always reach it.
            self.query = query

            if query.start() {
                logger.info("☁️ iCloud monitor started")
            } else {
                logger.warning("☁️ iCloud metadata query failed to start")
                notificationCenter.removeObserver(gatherToken)
                notificationCenter.removeObserver(updateToken)
                self.query = nil
                Task { @MainActor in
                    isQueryActive = false
                }
            }
        }
    }

    /// Starts downloading the files iCloud lists but hasn't put on this
    /// device, as on a fresh install. Call on `queryQueue`.
    private nonisolated func requestMissingDownloads() {
        guard let query else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        guard let items = query.results as? [NSMetadataItem] else { return }
        for item in items {
            let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            guard status == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded,
                  item.value(forAttribute: NSMetadataUbiquitousItemIsDownloadingKey) as? Bool != true,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
            let url = URL(fileURLWithPath: path)
            requestDownload(url)
            logger.info("☁️ triggered download for evicted iCloud file: \(url.lastPathComponent, privacy: .public)")
        }
    }

    func markLocalWrite() {
        lastWriteDate = Date()
    }

    private func queryDidFinishGathering() {
        logger.info("☁️ initial iCloud gather complete")
        notificationCenter.post(name: .iCloudInitialGatherDidFinish, object: nil)
        scheduleReload()
    }

    private func queryDidUpdate() {
        logger.info("☁️ iCloud files changed, scheduling reload")
        scheduleReload()
    }

    private func appDidEnterForeground() {
        logger.info("☁️ app foregrounded — scheduling proactive iCloud sync")
        startQueryIfNeeded()
        refreshICloudAvailability()
        scheduleReload()
    }

    /// How much longer a reload must wait so it lands outside the window
    /// after a local write, or nil to reload now.
    nonisolated static func reloadDeferral(sinceLastWrite: TimeInterval, window: TimeInterval) -> TimeInterval? {
        sinceLastWrite > window ? nil : window - sinceLastWrite + 0.1
    }

    private func scheduleReload() {
        debounceTask?.cancel()
        debounceTask = Task {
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

            notificationCenter.post(name: .dataDidSync, object: nil)
            logger.info("☁️ remote sync: triggered data reload")
        }
    }
}
