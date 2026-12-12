import Foundation

/// Counts a screen's existing notion of remaining work alongside today's completions.
struct TodayProgress: Equatable {
    let completedCount: Int
    let outstandingCount: Int

    var totalCount: Int { completedCount + outstandingCount }

    var fractionComplete: Double {
        guard totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(totalCount)
    }

    init(completedCount: Int, outstandingCount: Int) {
        self.completedCount = max(completedCount, 0)
        self.outstandingCount = max(outstandingCount, 0)
    }
}
