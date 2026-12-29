# ADultingHD

Gamified household task management app for iOS and macOS. Turns adulting chores into an XP-based game with streaks, levels, achievements, and supply tracking.

## Tech Stack

- Swift 6.0, SwiftUI, Swift Charts
- iOS 17.0+ / macOS 14.0+
- XcodeGen (`project.yml` is source of truth, not `.xcodeproj`)
- JSON file-based storage in Documents, mirrored to iCloud Documents for cross-device sync
- Bundle ID: `net.shadowpuppet.ADultingHD`

## Build Commands

Several agents may build on this Mac at once. Work in your own worktree and
build through `scripts/xc.sh`, which gives each checkout its own simulator and
DerivedData and shares a few build slots Mac-wide. Don't call `xcodebuild`
with `name=iPhone 17 Pro` directly. See [docs/parallel-agents.md](docs/parallel-agents.md).

```bash
scripts/xc.sh build ios        # or macos
scripts/xc.sh test ios         # unit tests; or macos; extra args go to xcodebuild
scripts/xc.sh uitest
scripts/xc.sh status           # who holds the build slots
scripts/xc.sh clean            # before removing a worktree
./deploy.sh --export-only      # signing check; merging to main uploads to TestFlight
```

## Architecture

- **Models** (`ADultingHD/Models/`): All data types — HouseholdTask, TaskCompletion, UserProfile, Achievement
- **Data** (`ADultingHD/Data/`): Built-in task-template library with 50+ suggested rooms, supplies, schedules, and difficulty values
- **Storage and sync** (`ADultingHD/Storage/`): `DataStore` coordinates app state; task, household, invitation, and cloud operations live in `DataStore+*.swift` extensions. `TaskStore` owns JSON persistence and iCloud Documents mirroring. See [`docs/cloudkit-sharing.md`](docs/cloudkit-sharing.md) for sync boundaries and the full CloudKit design.
- **Views** (`ADultingHD/Views/`) use `TabView` on iOS, sidebar-adaptable tabs on macOS 15+, and `NavigationSplitView` on macOS 14.
- **Theme** (`ADultingHD/Theme/`): Adaptive colors for light/dark mode

## Key Conventions

- Engine/model functions are pure — no state mutation, no I/O
- Platform-specific code guarded with `#if os(macOS)` / `#if os(iOS)`
- Gamification: XP per task (difficulty-based), levels, streaks, achievements
- A task name is the only required planning input. Room is an optional freeform string; schedule, scope/assignment, difficulty, checklist, and supplies are optional configuration. Catalog entries are editable templates, not a required hierarchy.

## Changing Persisted Models

- A new field on a saved type (`HouseholdTask`, `UserProfile`, `TaskCompletion`, `AvatarState`, `Household`) must be optional or have a default in its `init(from:)`. Only identity fields may be required.
- Never rename a stored raw value (`TaskFrequency`, `SupplyStock`, …). Change `displayName` instead; `PersistedModelFixtureTests` pins the raw values.
- `CloudMirror.fingerprint(of:)` hashes are saved in `cloud_state.json`. A field added to `HouseholdTask.toCKRecord` also belongs in `CloudMirror.TaskSyncFields`, and that change must drop stored baselines, or every chore looks edited and overwrites housemates' copies. `CloudKitRecordTests` pins both.
- When the on-disk shape changes, add a new `ADultingHDTests/Fixtures/vN/` folder with files named `<name>_vN.json` (the test bundle flattens folders). Never edit an existing fixture.

## iCloud and CloudKit Sync

`TaskStore` owns local JSON persistence and iCloud Documents mirroring;
CloudKit carries shared household records. Sync behavior, storage boundaries,
and recovery details are maintained in the [CloudKit sharing guide](docs/cloudkit-sharing.md).
Unit tests use isolated temporary directories and do not access system iCloud.

## CloudKit Household Sharing

Cross-Apple-ID household sharing via `CKShare` + `UICloudSharingController`. See [`docs/cloudkit-sharing.md`](docs/cloudkit-sharing.md) for the full architecture, setup prerequisites, deploy.sh re-sign dance, and known gotchas (TestFlight share-URL routing, schema deploy ordering, entitlement wildcards App Store Connect rejects).

Quick map:
- `CloudKitSync.runtimeSupportsCloudKit` — keeps unsigned/test builds away from `CKContainer(identifier:)`, which traps if entitlements aren't in the signed profile
- `CloudKitSync.shared` — zone + share management
- `DataStore.prepareHouseholdShare()` in [DataStore+CloudSync.swift](ADultingHD/Storage/DataStore+CloudSync.swift) starts the invite flow.
- `Views/Household/CloudShareSheet.swift` — native iOS share sheet wrapper
- `deploy.sh` — post-export `codesign` re-sign to reinject entitlements the archive/export dance strips

## Workflow

**Always run `/simplify` before building.** Any time changed code is about to be built (`xcodebuild`, `./deploy.sh`, or a test run), first invoke `/simplify` to review the diff for reuse, quality, and efficiency. Fix anything it flags, then build. This catches redundancy, dead state, and perf regressions while they're cheap to address — not after they've shipped.

After completing a significant feature or enhancement:
1. Run `/simplify` (again if code has changed since the pre-build run) and fix any remaining issues
2. Run `scripts/xc.sh test macos` if app code, tests, or `project.yml` changed: CI does not run the macOS tests
3. Open a PR. Merging to `main` is the release: CI runs the iOS unit tests, then ships both platforms to TestFlight
4. If the change ships something a tracker issue or GOALS.md milestone describes as planned/unimplemented, close or update that issue and reconcile GOALS.md in the same PR — don't let shipped work linger as open backlog. Run `/do:replan --issues` periodically to catch anything missed.
