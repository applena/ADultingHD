Release a new build to TestFlight.

## How releases happen

Merging to `main` is the release: CI (`.github/workflows/ci.yml`) runs the iOS
unit tests (macOS tests run locally before the PR), then `./deploy.sh --all --skip-tests` uploads both
platforms to TestFlight. A superseded `main` push is skipped.

The build number comes only from App Store Connect (highest uploaded build + 1,
or `project.yml`'s if higher). It is passed to `xcodebuild` on the command line;
nothing is written to or committed in Git.

## Manual run

Only needed when CI cannot deploy. Run from a clean `main` that matches
`origin/main`:

1. `./deploy.sh` from the project root. It will:
   - Source `.env` for API credentials
   - Query App Store Connect for the next build number
   - Regenerate the Xcode project via `xcodegen generate`
   - Run unit tests on an iOS simulator
   - Archive, seed entitlements, export, verify, and upload
2. `git status` stays clean; there is nothing to commit or push.

## Options
- `./deploy.sh --skip-tests` — skip test run
- `./deploy.sh --macos` — build macOS only
- `./deploy.sh --all` — build both iOS and macOS
- `./deploy.sh --all --export-only` — archive, sign, and verify without uploading (any branch, with a clean worktree that is pushed and identical to its remote)
- `--no-bump` — accepted as a no-op

## Prerequisites
- `.env` file with `APPSTORE_API_KEY_ID`, `APPSTORE_ISSUER_ID`, `APPSTORE_API_PRIVATE_KEY_PATH`, and `TEAM_ID`
- API key (.p8 file) at the path specified in `.env`
