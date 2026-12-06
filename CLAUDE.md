# ADultingHD

Gamified household task management app for iOS and macOS. Turns adulting chores into an XP-based game with streaks, levels, achievements, and supply tracking.

## Tech Stack

- Swift 6.0, SwiftUI, Swift Charts
- iOS 17.0+ / macOS 14.0+
- XcodeGen (`project.yml` is source of truth, not `.xcodeproj`)
- JSON file-based storage in Documents, mirrored to iCloud Documents for cross-device sync
- Bundle ID: `net.shadowpuppet.ADultingHD`

## Build Commands

```bash
xcodegen generate
xcodebuild build -project ADultingHD.xcodeproj -scheme ADultingHD_iOS \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -configuration Debug CODE_SIGNING_ALLOWED=NO -quiet
xcodebuild build -project ADultingHD.xcodeproj -scheme ADultingHD_macOS \
  -destination 'platform=macOS' -configuration Debug CODE_SIGNING_ALLOWED=NO -quiet
./deploy.sh          # TestFlight deployment
./deploy.sh --skip-tests
```

## Architecture

- **Models** (`ADultingHD/Models/`): All data types — HouseholdTask, TaskCompletion, UserProfile, Achievement
- **Data** (`ADultingHD/Data/`): Built-in task-template library with 50+ suggested rooms, supplies, schedules, and difficulty values
- **Storage** (`ADultingHD/Storage/`): JSON file persistence with iCloud Documents sync (`ICloudMonitor` + `TaskStore` dual-writes)
- **Views** (`ADultingHD/Views/`): Platform-adaptive — `NavigationSplitView` on macOS, `TabView` on iOS
- **Theme** (`ADultingHD/Theme/`): Adaptive colors for light/dark mode

## Key Conventions

- Engine/model functions are pure — no state mutation, no I/O
- Platform-specific code guarded with `#if os(macOS)` / `#if os(iOS)`
- Gamification: XP per task (difficulty-based), levels, streaks, achievements
- A task name is the only required planning input. Room is an optional freeform string; schedule, scope/assignment, difficulty, checklist, and supplies are optional configuration. Catalog entries are editable templates, not a required hierarchy.

## Changing Persisted Models

- A new field on a saved type (`HouseholdTask`, `UserProfile`, `TaskCompletion`, `AvatarState`, `Household`) must be optional or have a default in its `init(from:)`. Only identity fields may be required.
- Never rename a stored raw value (`TaskFrequency`, `SupplyStock`, …). Change `displayName` instead; `PersistedModelFixtureTests` pins the raw values.
- When the on-disk shape changes, add a new `ADultingHDTests/Fixtures/vN/` folder with files named `<name>_vN.json` (the test bundle flattens folders). Never edit an existing fixture.

## iCloud Sync Pattern

All files in `TaskStore` are dual-written: once to the local Documents directory (`~/Documents/ADultingHD/`), once to the iCloud ubiquity container (`iCloud.net.shadowpuppet.ADultingHD/Documents/ADultingHD/`). Loads prefer the newest valid copy, falling back when a newer copy is unreadable. Unreadable bytes are retained before a later save replaces them. On a fresh install, the first-launch bootstrap index is written locally only (marker file `.cloud-reconciliation-pending`) and the shared files (`households.json`, `profile.json`, `completions.json`) are not mirrored until iCloud's first metadata gather shows no remote index; a remote index always wins over an unmirrored bootstrap. Unit tests use isolated temporary directories with no system iCloud access. iCloud Drive can stall file access for minutes while it first indexes a large Drive; `CloudPathProbe` gives each iCloud folder's first touch 2s, after which `TaskStore` uses local copies until the folder answers and then reloads.

A cloud-backed (shared or joined) household is the exception for tasks: its shared tasks travel through CloudKit only, and its iCloud copies hold just its personal tasks and completions (`private_tasks.json`, `private_completions.json`). Privacy lives on the record (`HouseholdTask.isPersonal`, `TaskCompletion.isPersonal`); making a shared task personal deletes it and this household's completions of it from the zone. A `.privateOnly` save whose personal records are unchanged never replaces a newer private iCloud copy, so another device's "made personal" survives this device's CloudKit pull removing the shared copy. Completion history is per household (`households/<id>/completions.json`); the global `completions.json` keeps only history with no listed household (see `TaskMirror` and "Sync model" in `docs/cloudkit-sharing.md`).

The active household is per device: it lives in a local-only `device_state.json` and is applied over the synced `households.json` (falling back to the synced value when missing or stale). For shared households, CloudKit sync pushes only changed records; see "Sync model" in `docs/cloudkit-sharing.md`.

`ICloudMonitor` (Storage/ICloudMonitor.swift) watches the iCloud container via `NSMetadataQuery` for `*.json` changes from other devices. On detection it debounces 2s, checks a 5s write-suppression window (to ignore our own iCloud writes), then posts `.dataDidSync` which `DataStore.startSyncObserver()` handles by calling `load()`.

## CloudKit Household Sharing

Cross-Apple-ID household sharing via `CKShare` + `UICloudSharingController`. See [`docs/cloudkit-sharing.md`](docs/cloudkit-sharing.md) for the full architecture, setup prerequisites, deploy.sh re-sign dance, and known gotchas (TestFlight share-URL routing, schema deploy ordering, entitlement wildcards App Store Connect rejects).

Quick map:
- `CloudKitSync.runtimeSupportsCloudKit` — keeps unsigned/test builds away from `CKContainer(identifier:)`, which traps if entitlements aren't in the signed profile
- `CloudKitSync.shared` — zone + share management
- `DataStore.prepareHouseholdShare()` — entry point for the invite UI
- `Views/Household/CloudShareSheet.swift` — native iOS share sheet wrapper
- `deploy.sh` — post-export `codesign` re-sign to reinject entitlements the archive/export dance strips

## Workflow

**Always run `/simplify` before building.** Any time changed code is about to be built (`xcodebuild`, `./deploy.sh`, or a test run), first invoke `/simplify` to review the diff for reuse, quality, and efficiency. Fix anything it flags, then build. This catches redundancy, dead state, and perf regressions while they're cheap to address — not after they've shipped.

After completing a significant feature or enhancement:
1. Run `/simplify` (again if code has changed since the pre-build run) and fix any remaining issues
2. Open a PR. Merging to `main` is the release: CI runs the unit tests, then ships both platforms to TestFlight
3. If the change ships something a tracker issue or GOALS.md milestone describes as planned/unimplemented, close or update that issue and reconcile GOALS.md in the same PR — don't let shipped work linger as open backlog. Run `/do:replan --issues` periodically to catch anything missed.
