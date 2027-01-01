#!/usr/bin/env bash
# Runs `xcodebuild test...` and stops it at the first failed or crashed test,
# so a red run doesn't hold an xcode-27 runner while the rest of the suite runs.
# Usage: fail-fast.sh <command> [args...]
set -euo pipefail

dir=$(mktemp -d)
pid=""
cleanup() {
  if [ -n "$pid" ]; then kill -9 "$pid" 2>/dev/null || true; fi
  rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

mkfifo "$dir/output"
"$@" > "$dir/output" 2>&1 &
pid=$!

# XCTest prints a case's assertion messages before its "failed (" line, so
# stopping there keeps them. A crash has no such line, only the restart notice.
if awk '
  { print; fflush() }
  /^Test [Cc]ase .* failed \(/ || /^Restarting after unexpected exit/ { exit 1 }
' < "$dir/output"; then
  status=0
  wait "$pid" || status=$?
  pid=""
  exit "$status"
fi

echo "::error::Stopped at the first test failure; the remaining tests did not run."
kill "$pid" 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
  kill -0 "$pid" 2>/dev/null || break
  sleep 1
done
exit 1
