# Running several agents at once

Several agents (or people) can work on different ADultingHD PRs at the same
time on one Mac and in GitHub Actions. This page covers what keeps them from
colliding and from exhausting the machine or the CI runner pool.

## On the Mac

### One worktree per task

Every task works in its own git worktree, never in another task's checkout:

```bash
git fetch origin main
git worktree add -b <branch> ~/github.com/atomantic/ADultingHD-worktrees/<task> origin/main
```

A worktree generates its own `ADultingHD.xcodeproj` (it is gitignored), so
`xcodegen` in one worktree never rewrites another's project.

### Build and test with `scripts/xc.sh`

```bash
scripts/xc.sh build ios       # or macos
scripts/xc.sh test ios        # iOS unit tests
scripts/xc.sh test macos      # macOS unit tests
scripts/xc.sh test ios -only-testing:ADultingHDTests_iOS/StorageRecoveryTests
scripts/xc.sh uitest -skip-testing:ADultingHDUITests/ScreenshotTests
```

Calling `xcodebuild` directly with `name=iPhone 17 Pro` and the default
DerivedData is what makes parallel agents trip over each other. The wrapper
gives each checkout:

| Shared resource | Collision without the wrapper | What `xc.sh` does |
| --- | --- | --- |
| CPU | Every `xcodebuild` starts one compile job per core; four at once starve each other and any booting simulator | A Mac-wide pool of build slots (default `cores / 6`, so 3 on an 18-core Mac), held only while compiling. Each build takes `cores / slots` jobs; extra builds queue and say who holds the slots |
| Simulator | Every run picks the one `iPhone 17 Pro`, so two test runs install and launch over each other | A simulator per checkout, named `ADultingHD-<id> (<folder>)`, booted only after the tests compile and shut down afterwards |
| DerivedData | Two builds into one DerivedData fight over its build database | `build/DerivedData-ios` and `build/DerivedData-macos` inside the checkout, one build at a time per platform |
| macOS test host | Two macOS test runs launch the app under the same bundle id | macOS test runs take a Mac-wide lock and run one at a time |
| Project file | — | `xcodegen generate --use-cache` regenerates only when `project.yml` or the file list changed |

`scripts/xc.sh status` lists who holds each slot and which simulators are
booted. A lock whose process has died is taken over automatically.

Other heavy commands take a slot with `scripts/xc.sh run -- <command>`.
`deploy.sh` (its archive step), `scripts/screenshots.sh`, and
`scripts/test-sharing.sh` already do, and `deploy.sh` runs its unit-test gate
through `scripts/xc.sh test ios`.

Tune with environment variables: `ADHD_BUILD_SLOTS` (concurrent builds),
`ADHD_BUILD_JOBS` (compile jobs per build), and `ADHD_KEEP_SIM=1` to leave the
simulator booted after a test run, for example to poke at the app.

### Cleaning up

DerivedData lives in the worktree's `build/` and goes with it. Simulators of
removed worktrees are deleted the next time any checkout creates one, or right
away with `scripts/xc.sh prune`. To clean up a worktree you keep:

```bash
scripts/xc.sh clean    # deletes this checkout's simulator and DerivedData
```

### Deploying

Merging to `main` is the release; CI uploads to TestFlight. Agents don't run
`./deploy.sh` to upload: a local upload races CI for the next build number
(App Store Connect's highest plus one). `./deploy.sh --export-only` to check
signing is fine; it works in `build/deploy`. The script deletes that folder on
success and leaves it in place after a failure.

## In GitHub Actions

The `xcode-27` runner pool is the bottleneck: jobs often wait 15 to 30
minutes for a runner. The workflows spend as little of it as they can:

- A newer push to a PR **or to `main`** cancels the older run's tests. The
  deploy job skips `main` commits that newer code supersedes, so merging several
  PRs in a row tests and deploys only the newest `main`. A docs-only commit
  that follows a code commit deploys the current head, since it starts no run.
- Merging or closing a PR cancels its queued and running CI: the close event
  starts a run that supersedes it and needs no runner itself. `main`'s own run
  tests the merge.
- Pushes that only touch Markdown, `docs/`, `LICENSE`, `.claude/`, or
  `.quality.json` run nothing.
- The nightly UI tests skip a commit that already passed them, and the UI-test
  simulator boots only after the build finishes.
- The TestFlight job is serialized per branch and never cancelled, so two
  deploys never compute the same build number.
- [`rerun-unacquired.yml`](../.github/workflows/rerun-unacquired.yml) retries
  `main` runs that never got a runner, unless a newer run superseded them.

To save runners, push a PR when it is ready for CI rather than after every
commit, and test locally with `scripts/xc.sh` first.
