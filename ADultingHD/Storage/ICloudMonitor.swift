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
    func stop()
    func disableUpdates()
    func enableUpdates()
}

extension NSMetadataQuery: MetadataQuerying {}

/// Owns an `NSMetadataQuery` and its notification observers exclusively on a
/// dedicated serial `OperationQueue`, as `NSMetadataQuery` requires when
/// started off the main thread.
private final class MetadataQuerySession: @unchecked Sendable {
    private let queue: OperationQueue
    private let notificationCenter: NotificationCenter
    private let stopRequested = OSAllocatedUnfairLock(initialState: false)
    private var query: (any MetadataQuerying)?
    private var observerTokens: [NSObjectProtocol] = []
    private var tornDown = false

    private var isStopRequested: Bool {
        stopRequested.withLock { $0 }
    }

    init(queue: OperationQueue, notificationCenter: NotificationCenter) {
        self.queue = queue
        self.notificationCenter = notificationCenter
    }

    func start(
        queryFactory: @escaping @Sendable () -> any MetadataQuerying,
        onStarted: @escaping @Sendable () -> Void,
        onGatherComplete: @escaping @Sendable () -> Void,
        onUpdate: @escaping @Sendable () -> Void,
        onStartFailed: @escaping @Sendable () -> Void
    ) {
        queue.addOperation { [weak self] in
            guard let self, !self.isStopRequested else { return }

            let query = queryFactory()
            query.operationQueue = self.queue
            query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
            query.predicate = NSPredicate(format: "%K LIKE '*.json'", NSMetadataItemFSNameKey)

            let gatherToken = self.notificationCenter.addObserver(
                forName: .NSMetadataQueryDidFinishGathering,
                object: query,
                queue: self.queue
            ) { [weak self] _ in
                guard let self, !self.isStopRequested, let query = self.query else { return }
                query.disableUpdates()
                // Trigger download for any evicted iCloud placeholders — covers
                // fresh installs where files exist in iCloud but haven't been
                // downloaded to this device yet.
                Self.triggerEvictedDownloads(from: query.results)
                query.enableUpdates()
                onGatherComplete()
            }

            let updateToken = self.notificationCenter.addObserver(
                forName: .NSMetadataQueryDidUpdate,
                object: query,
                queue: self.queue
            ) { [weak self] _ in
                guard let self, !self.isStopRequested else { return }
                onUpdate()
            }

            self.query = query
            self.observerTokens = [gatherToken, updateToken]

            guard !self.isStopRequested else {
                self.tearDownOnQueue(stopQuery: false)
                return
            }

            if query.start() {
                logger.info("☁️ iCloud monitor started")
                onStarted()
            } else {
                logger.warning("☁️ iCloud metadata query failed to start")
                self.tearDownOnQueue(stopQuery: false)
                onStartFailed()
            }
        }
    }

    deinit {
        for token in observerTokens {
            notificationCenter.removeObserver(token)
        }
    }

    func stop() {
        stopRequested.withLock { $0 = true }
        // Retain self through teardown so observer removal, query.stop(), and
        // release of the NSMetadataQuery all happen on `queue` even after the
        // monitor drops its reference.
        queue.addOperation {
            self.tearDownOnQueue(stopQuery: true)
        }
    }

    private func tearDownOnQueue(stopQuery: Bool) {
        guard !tornDown else { return }
        tornDown = true
        for token in observerTokens {
            notificationCenter.removeObserver(token)
        }
        observerTokens.removeAll()
        if stopQuery {
            query?.stop()
        }
        query = nil
    }

    private static func triggerEvictedDownloads(from results: [Any]) {
        guard let items = results as? [NSMetadataItem] else { return }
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
}

/// Watches for iCloud file changes and triggers a reload when the remote files update.
@MainActor @Observable
final class ICloudMonitor {
    static let shared = ICloudMonitor()

    private final class CleanupToken: @unchecked Sendable {
        private let lock = NSLock()
        private let notificationCenter: NotificationCenter
        private var foregroundObserver: NSObjectProtocol?
        private var session: MetadataQuerySession?

        init(notificationCenter: NotificationCenter) {
            self.notificationCenter = notificationCenter
        }

        func installForegroundObserver(_ observer: NSObjectProtocol) {
            let previous = lock.withLock { () -> NSObjectProtocol? in
                let old = foregroundObserver
                foregroundObserver = observer
                return old
            }
            if let previous {
                notificationCenter.removeObserver(previous)
            }
        }

        func installSession(_ session: MetadataQuerySession) {
            let previous = lock.withLock { () -> MetadataQuerySession? in
                let old = self.session
                self.session = session
                return old
            }
            previous?.stop()
        }

        func clearSession() {
            let previous = lock.withLock { () -> MetadataQuerySession? in
                let old = self.session
                self.session = nil
                return old
            }
            previous?.stop()
        }

        func tearDown() {
            let (observer, session) = lock.withLock {
                let current = (foregroundObserver, self.session)
                foregroundObserver = nil
                self.session = nil
                return current
            }
            if let observer {
                notificationCenter.removeObserver(observer)
            }
            session?.stop()
        }

        deinit {
            tearDown()
        }
    }

    private enum QueryState {
        case idle
        case starting
        case running
    }

    private let isRunningUnitTests: () -> Bool
    private let queryFactory: @Sendable () -> any MetadataQuerying
    private let checkICloudAvailability: @Sendable () -> Bool
    private let notificationCenter: NotificationCenter
    private let debounceInterval: TimeInterval
    private let writeSuppressionWindow: TimeInterval
    private let queryQueue: OperationQueue
    private let cleanup: CleanupToken

    private var isStarted = false
    private var queryState: QueryState = .idle
    private var retryQueryOnStartFailure = false
    private var sessionGeneration: UInt64 = 0
    private var queryGeneration: UInt64 = 0
    private var availabilityWorker: Task<Bool?, Never>?
    private var needsFollowUpAvailabilityRefresh = false
    private var debounceTask: Task<Void, Never>?
    private var lastWriteDate = Date.distantPast

    var isQueryActive: Bool { queryState != .idle }
    private(set) var isICloud = false

    init(
        isRunningUnitTests: @escaping () -> Bool = { ProcessInfo.processInfo.isRunningUnitTests },
        queryFactory: @escaping @Sendable () -> any MetadataQuerying = { NSMetadataQuery() },
        checkICloudAvailability: @escaping @Sendable () -> Bool = {
            FileManager.default.url(forUbiquityContainerIdentifier: CloudConfig.containerID) != nil
        },
        notificationCenter: NotificationCenter = .default,
        debounceInterval: TimeInterval = 2.0,
        writeSuppressionWindow: TimeInterval = 5.0
    ) {
        self.isRunningUnitTests = isRunningUnitTests
        self.queryFactory = queryFactory
        self.checkICloudAvailability = checkICloudAvailability
        self.notificationCenter = notificationCenter
        self.debounceInterval = debounceInterval
        self.writeSuppressionWindow = writeSuppressionWindow
        let queue = OperationQueue()
        queue.name = "net.shadowpuppet.ADultingHD.iCloudMonitor"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        self.queryQueue = queue
        self.cleanup = CleanupToken(notificationCenter: notificationCenter)
    }

    /// Apple says not to resolve the ubiquity container on the main thread:
    /// the first call can block while the container is set up.
    private func refreshICloudAvailability(generation: UInt64) {
        if availabilityWorker != nil {
            needsFollowUpAvailabilityRefresh = true
            return
        }
        needsFollowUpAvailabilityRefresh = false
        let check = checkICloudAvailability
        let worker = Task.detached { () -> Bool? in
            guard !Task.isCancelled else { return nil }
            return check()
        }
        availabilityWorker = worker
        Task { @MainActor [weak self] in
            let available = await worker.value
            guard let self else { return }
            self.availabilityWorker = nil
            if self.isStarted, self.sessionGeneration == generation, let available {
                self.isICloud = available
            }
            if self.isStarted, self.needsFollowUpAvailabilityRefresh {
                self.needsFollowUpAvailabilityRefresh = false
                self.refreshICloudAvailability(generation: self.sessionGeneration)
            }
        }
    }

    func start() {
        guard !isRunningUnitTests() else { return }

        if !isStarted {
            isStarted = true
            sessionGeneration &+= 1
            let generation = sessionGeneration

            refreshICloudAvailability(generation: generation)

            #if os(iOS)
            let foregroundNotification = UIApplication.willEnterForegroundNotification
            #else
            let foregroundNotification = NSApplication.willBecomeActiveNotification
            #endif
            let foregroundObserver = notificationCenter.addObserver(
                forName: foregroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.appDidEnterForeground(generation: generation)
                }
            }
            cleanup.installForegroundObserver(foregroundObserver)
        }

        guard queryState == .idle else { return }

        queryState = .starting
        retryQueryOnStartFailure = false
        queryGeneration &+= 1
        let activeQueryGeneration = queryGeneration

        let session = MetadataQuerySession(queue: queryQueue, notificationCenter: notificationCenter)
        cleanup.installSession(session)

        session.start(
            queryFactory: queryFactory,
            onStarted: { [weak self] in
                Task { @MainActor in
                    self?.queryDidStart(queryGeneration: activeQueryGeneration)
                }
            },
            onGatherComplete: { [weak self] in
                Task { @MainActor in
                    self?.queryDidFinishGathering(queryGeneration: activeQueryGeneration)
                }
            },
            onUpdate: { [weak self] in
                Task { @MainActor in
                    self?.queryDidUpdate(queryGeneration: activeQueryGeneration)
                }
            },
            onStartFailed: { [weak self] in
                Task { @MainActor in
                    self?.queryDidFailToStart(queryGeneration: activeQueryGeneration)
                }
            }
        )
    }

    private func queryDidStart(queryGeneration: UInt64) {
        guard isStarted, self.queryGeneration == queryGeneration, queryState == .starting else { return }
        queryState = .running
        retryQueryOnStartFailure = false
    }

    private func queryDidFailToStart(queryGeneration: UInt64) {
        guard isStarted, self.queryGeneration == queryGeneration, queryState != .idle else { return }
        queryState = .idle
        cleanup.clearSession()
        if retryQueryOnStartFailure {
            retryQueryOnStartFailure = false
            start()
        }
    }

    func stop() {
        isStarted = false
        queryState = .idle
        retryQueryOnStartFailure = false
        sessionGeneration &+= 1
        queryGeneration &+= 1
        needsFollowUpAvailabilityRefresh = false
        availabilityWorker?.cancel()
        debounceTask?.cancel()
        debounceTask = nil
        cleanup.tearDown()
    }

    func markLocalWrite() {
        lastWriteDate = Date()
    }

    private func queryDidFinishGathering(queryGeneration: UInt64) {
        guard isStarted, queryState != .idle, self.queryGeneration == queryGeneration else { return }
        logger.info("☁️ initial iCloud gather complete")
        notificationCenter.post(name: .iCloudInitialGatherDidFinish, object: nil)
        guard isStarted, queryState != .idle, self.queryGeneration == queryGeneration else { return }
        scheduleReload()
    }

    private func queryDidUpdate(queryGeneration: UInt64) {
        guard isStarted, queryState != .idle, self.queryGeneration == queryGeneration else { return }
        logger.info("☁️ iCloud files changed, scheduling reload")
        scheduleReload()
    }

    private func appDidEnterForeground(generation: UInt64) {
        guard isStarted, sessionGeneration == generation else { return }
        logger.info("☁️ app foregrounded — scheduling proactive iCloud sync")
        switch queryState {
        case .idle:
            start()
        case .starting:
            retryQueryOnStartFailure = true
        case .running:
            break
        }
        refreshICloudAvailability(generation: generation)
        scheduleReload()
    }

    /// How much longer a reload must wait so it lands outside the window
    /// after a local write, or nil to reload now.
    nonisolated static func reloadDeferral(sinceLastWrite: TimeInterval, window: TimeInterval) -> TimeInterval? {
        sinceLastWrite > window ? nil : window - sinceLastWrite + 0.1
    }

    private func scheduleReload() {
        debounceTask?.cancel()
        let debounceInterval = self.debounceInterval
        let writeSuppressionWindow = self.writeSuppressionWindow
        let generation = self.sessionGeneration
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(debounceInterval))
            // A change landing just after our own write may be a genuine
            // remote edit, not our echo: defer it past the window, never drop it.
            while !Task.isCancelled {
                let wait: TimeInterval? = {
                    guard let self, self.isStarted, self.sessionGeneration == generation else { return nil }
                    return Self.reloadDeferral(
                        sinceLastWrite: Date().timeIntervalSince(self.lastWriteDate),
                        window: writeSuppressionWindow
                    )
                }()
                guard let wait else { break }
                logger.info("☁️ deferring reload \(String(format: "%.1f", wait))s past a local write")
                try? await Task.sleep(for: .seconds(wait))
            }
            guard let self, !Task.isCancelled, self.isStarted, self.sessionGeneration == generation else { return }

            self.notificationCenter.post(name: .dataDidSync, object: nil)
            logger.info("☁️ remote sync: triggered data reload")
        }
    }
}
