/// What a CloudKit silent push came to.
enum RemoteCloudKitChangeResult: Sendable {
    case newData, noData, failed
}

/// Carries a silent push from the AppDelegate to the data store.
@MainActor
enum RemoteCloudKitChange {
    typealias Handler = @MainActor () async -> RemoteCloudKitChangeResult

    /// Set while the app launches, so it is in place before any push arrives.
    static var handler: Handler?

    /// Runs `handler` and returns its result, or `.failed` once `timeout`
    /// passes: iOS allows a background push about 30 seconds. The handler is
    /// left running, since a half-applied pull is worse than a late one.
    static func deliver(
        to handler: Handler?, timeout: Duration = .seconds(25)
    ) async -> RemoteCloudKitChangeResult {
        guard let handler else { return .noData }
        let (results, continuation) = AsyncStream.makeStream(of: RemoteCloudKitChangeResult.self)
        Task { continuation.yield(await handler()) }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            continuation.yield(.failed)
        }
        defer { deadline.cancel() }
        for await first in results { return first }
        return .failed
    }
}
