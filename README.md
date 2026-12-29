# ADultingHD

Gamified household task management for iOS and macOS. Turns adulting
chores into an XP-based game — streaks, levels, achievements, supply
tracking, and cross-device household sharing via iCloud.

**Bundle ID**: `net.shadowpuppet.ADultingHD`
**Platforms**: iOS 17.0+, macOS 14.0+
**Language**: Swift 6.0 / SwiftUI / Swift Charts

## Features

- Freeform household tasks that require only a name; room, personal or
  household scope, assignee, schedule, supplies, checklist, and difficulty
  are optional configuration
- 50+ editable task templates spanning kitchen, laundry, bathroom,
  bedroom, living room, yard, garage, and seasonal maintenance
- Per-task XP with difficulty multipliers, streak bonuses, and
  period-consistency bonuses (daily / weekly / monthly)
- Level-up and achievement celebrations
- Supply tracking (toilet paper, paper towels, etc.) with
  low/out-of-stock status tracking and a shopping list
- Customizable avatar shop — earn coins, unlock gear
- **Pro unlock** (`$9.99` one-time IAP) — multiple households, advanced
  stats, all achievements, hero avatars, unlimited custom tasks,
  seasonal suggestions, shopping list export, and backup export/import
- **iCloud Documents sync** — tasks/completions/profile mirror to your
  iCloud so your data follows you across devices you own
- **CloudKit household sharing** (free) — invite roommates or family
  members via Apple's native share sheet; everyone sees the same
  tasks and competes on the household leaderboard

## Build

This project uses [XcodeGen](https://github.com/yonaskolb/XcodeGen).
`project.yml` is source of truth. The generated `ADultingHD.xcodeproj` is not
in Git, so there is nothing for Xcode to open until you run `xcodegen generate`
(`brew install xcodegen`; CI pins XcodeGen 2.46.0 in
`.github/actions/setup-xcodegen`).

```bash
# Regenerate Xcode project from project.yml
xcodegen generate

# Build & verify (iOS simulator, unsigned)
xcodebuild build -project ADultingHD.xcodeproj -scheme ADultingHD_iOS \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -configuration Debug CODE_SIGNING_ALLOWED=NO -quiet

# Build & verify (macOS, unsigned)
xcodebuild build -project ADultingHD.xcodeproj -scheme ADultingHD_macOS \
  -destination 'platform=macOS' \
  -configuration Debug CODE_SIGNING_ALLOWED=NO -quiet

# Run the isolated unit-test suites (unsigned; separate derived data)
xcodebuild test -project ADultingHD.xcodeproj -scheme ADultingHD_iOS \
  -only-testing:ADultingHDTests_iOS \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -configuration Debug -derivedDataPath build/ios-tests \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO -quiet
xcodebuild test -project ADultingHD.xcodeproj -scheme ADultingHD_macOS \
  -only-testing:ADultingHDTests_macOS -destination 'platform=macOS' \
  -configuration Debug -derivedDataPath build/macos-tests \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO -quiet
```

If the named simulator is unavailable, list installed devices with
`xcrun simctl list devices available` and substitute an available iPhone name
or replace `name=iPhone 17 Pro` with `id=<UDID>`. The [CI workflow](.github/workflows/ci.yml) runs these unit
targets independently with separate derived-data directories.

## Deploy to TestFlight

Merging to `main` ships both platforms: CI runs the unit tests and then
`./deploy.sh --all --skip-tests`. Use `deploy.sh` directly only for a manual
upload from an up-to-date `main` or for an `--export-only` signing check.

```bash
./deploy.sh              # iOS only (default)
./deploy.sh --macos      # macOS only
./deploy.sh --all        # both
./deploy.sh --skip-tests # skip unit tests before archive
./deploy.sh --all --export-only  # archive, sign, and verify without uploading
```

The build number comes only from App Store Connect: `deploy.sh` takes the
highest uploaded build (or `project.yml`'s, if higher), adds one, and passes it
to `xcodebuild` on the command line. Git never records it, and the script never
modifies, commits, or pushes a tracked file. It then runs the iOS unit-test
target, and archives. UI tests remain available through the `ADultingHD_iOS`
scheme for explicit UI validation. The script then seeds each platform's
archive with a production entitlements dict (necessary because the API key is
Upload-scope only — see [`docs/cloudkit-sharing.md`](docs/cloudkit-sharing.md)),
exports and verifies every selected platform, then uploads via altool. Uploads
run only from `main`; `--export-only` can validate signing from any branch.
`--no-bump` is still accepted and does nothing.

Requires a `.env` file at the repo root with:

```bash
APPSTORE_API_KEY_ID=...
APPSTORE_ISSUER_ID=...
APPSTORE_API_PRIVATE_KEY_PATH=/abs/path/to/AuthKey_XXXX.p8
TEAM_ID=TYQ32QCF6K
```

### GitHub Actions

Pull requests and pushes to `main` run the iOS and macOS unit-test targets as
two parallel jobs (the iOS job boots its simulator while it compiles). A newer
push to a PR cancels the older run; pushes that only touch Markdown, `docs/`,
`LICENSE`, or `.claude/` run nothing. Once both test jobs pass, a current-head
`main` push is serialized with any other deployment and uploaded to both the
iOS and macOS TestFlight trains; the two platforms' Apple processing waits run
concurrently. A superseded push is skipped so an older queued workflow cannot
deploy after newer code, and an in-flight deploy is never cancelled.

GitHub sometimes assigns no runner to a job and cancels it in the queue.
[`rerun-unacquired.yml`](.github/workflows/rerun-unacquired.yml) retries such a
run of CI on `main`, or of the UI tests, at most twice. It leaves a run alone if
any job failed for another reason, or if a newer run has started since.

For code changes, CI runs the iOS and macOS unit suites described above as the
expected checks before merging. Functional UI tests
(`ADultingHDUITests`, minus `ScreenshotTests`) run nightly and on demand in
[`ui-tests.yml`](.github/workflows/ui-tests.yml), which uploads the `.xcresult`
when they fail. Run those tests locally with the command below. Screenshot
coverage is separate: `ScreenshotTests` captures App Store images and is
excluded from functional UI runs and CI; use [Screenshots](#screenshots) to
regenerate them. There is no macOS UI test target.

```bash
xcodebuild test -project ADultingHD.xcodeproj -scheme ADultingHD_iOS \
  -only-testing:ADultingHDUITests -skip-testing:ADultingHDUITests/ScreenshotTests \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

The deployment job requires these GitHub Actions secrets:

- `TEAM_ID`
- `APPSTORE_API_KEY_ID`
- `APPSTORE_ISSUER_ID`
- `APPSTORE_API_PRIVATE_KEY` (the contents of the `.p8` key)

The runner uses an ad-hoc signature only to seed the unsigned archive with the
production CloudKit/App Group entitlements. App Store Connect performs the final
Apple Distribution signing during export, so CI does not store an Apple signing
certificate. Running the workflow manually from any other branch is export-only:
it archives, signs, and verifies both platforms without uploading anything.

## Screenshots

`ScreenshotTests` drives the demo household through each tab. To regenerate
the App Store screenshots on an iPhone and an iPad simulator, run:

```bash
./scripts/screenshots.sh
```

PNGs land in `screenshots/<device>/` (git-ignored), named `01_Dashboard.png`
and so on. Pick other simulators with `IPHONE="iPhone 17 Pro" IPAD="iPad Air 13-inch (M3)"`.
macOS screenshots are captured by hand; there is no macOS UI test target.

## Architecture

- **App and navigation**: [`ADultingHDApp`](ADultingHD/App/ADultingHDApp.swift)
  wires app state; [`ContentView`](ADultingHD/Views/ContentView.swift) selects
  platform navigation and screens.
- **Views and shared controls**: [`ADultingHD/Views/`](ADultingHD/Views/)
  contains feature screens and reusable controls in `Views/Shared/`.
- **Models and templates**: [`Models/`](ADultingHD/Models/) defines persisted
  and derived types; [`Data/`](ADultingHD/Data/) provides task templates.
- **State and persistence**: [`DataStore.swift`](ADultingHD/Storage/DataStore.swift)
  coordinates state, with task, household, invitation, and cloud-sync
  operations in its [`DataStore` extensions](ADultingHD/Storage/). [`TaskStore`](ADultingHD/Storage/TaskStore.swift)
  owns JSON persistence and iCloud Documents mirroring. See the detailed
  [CloudKit and sync guide](docs/cloudkit-sharing.md) for sync boundaries.
- **Coordinators and services**: [`Storage/`](ADultingHD/Storage/) includes
  household sync and invitation coordinators; [`Services/`](ADultingHD/Services/)
  contains StoreKit, notification, and feedback managers.
- **Theme**: [`ADultingHD/Theme/`](ADultingHD/Theme/) provides adaptive colors.
- **Widget and tests**: [`ADultingHDWidget/`](ADultingHDWidget/) is the widget target;
  [`ADultingHDTests/`](ADultingHDTests/) holds unit tests and fixtures, and
  [`ADultingHDUITests/`](ADultingHDUITests/) covers iOS flows and screenshots.
  `project.yml` defines targets and schemes. See the [unit workflow](.github/workflows/ci.yml)
  and [UI workflow](.github/workflows/ui-tests.yml) for exact CI coverage.

Engine/model functions are pure — no state mutation, no I/O. Platform-specific
code is guarded with `#if os(macOS)` / `#if os(iOS)`.

## Documentation

- [`docs/cloudkit-sharing.md`](docs/cloudkit-sharing.md) — CloudKit setup,
  CKShare invite flow (`UICloudSharingController`), deploy.sh re-sign
  dance, App Store Connect submission gate for share-URL routing, and
  reusable skills that capture the debugging journey
- [`docs/design/ASSET_LICENSES.md`](docs/design/ASSET_LICENSES.md) — runtime
  artwork provenance and licensing
- [`CLAUDE.md`](CLAUDE.md) — codebase guide for AI coding assistants
- [`GOALS.md`](GOALS.md) — project goals and milestones
- [Issue tracker](https://github.com/applena/ADultingHD/issues) — current roadmap and backlog

## License

MIT — see [`LICENSE`](LICENSE). Copyright (c) 2026 Adam Eivy / ShadowPuppet, LLC.
