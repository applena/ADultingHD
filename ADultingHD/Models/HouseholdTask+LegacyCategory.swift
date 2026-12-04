import Foundation

// Legacy room/schedule compatibility for `HouseholdTask`.
//
// Before #54 every task had a required `category` (a fixed `TaskCategory`)
// and a required `frequency`. Rooms are now an optional freeform string, but
// two kinds of compatibility code must stay:
//
// - Decoding: `HouseholdTask.init(from:)`, `HouseholdTask(from: CKRecord)` and
//   the `task_planning.json` sidecar in `TaskStore` read the old `category` /
//   `frequency` keys so existing users' files and CloudKit records still load.
//   Never remove these.
// - Dual writes: tasks are still written with `category` and a non-empty
//   `frequency` (and CloudKit records with `planningSchemaVersion` plus the
//   legacy fields) so builds from before #54 can read new data. Remove them
//   only once every TestFlight/App Store build older than the first build
//   containing #54 has expired or been superseded (TestFlight builds expire
//   after 90 days; check App Store Connect for the oldest active build).
//   Tracked in #124.
//
// Nothing else should read `category`: views take a room's icon and color
// from `Theme.roomIcon` / `Theme.roomColor`.

extension HouseholdTask {
    /// The legacy category this task's room projects to, for the dual-written
    /// `category` field. A custom or missing room projects to `General`.
    var category: TaskCategory { TaskCategory.legacyFallback(for: room) }
}
