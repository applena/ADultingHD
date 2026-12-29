#!/bin/bash
# Build and test ADultingHD so several agents can work at once on one Mac.
#
#   scripts/xc.sh build  ios|macos [xcodebuild args...]
#   scripts/xc.sh test   ios|macos [xcodebuild args...]   unit tests
#   scripts/xc.sh uitest           [xcodebuild args...]   iOS UI tests
#   scripts/xc.sh run -- <command...>   run any heavy command in a build slot
#   scripts/xc.sh sim       print this checkout's simulator UDID, creating it
#   scripts/xc.sh status    show which checkouts hold build slots
#   scripts/xc.sh clean     delete this checkout's build output and simulator
#   scripts/xc.sh prune     delete simulators of checkouts that no longer exist
#
# Each checkout (main or a worktree) gets:
#   - its own DerivedData under build/, so builds never share a build database
#   - its own iPhone simulator, so test runs never install over each other
# All checkouts on the Mac share a few build slots, held while compiling, so a
# handful of agents queue for CPU instead of starving each other.
#
# Environment:
#   ADHD_BUILD_SLOTS  concurrent compiles on this Mac (default: cores / 6)
#   ADHD_BUILD_JOBS   compile jobs per xcodebuild (default: cores / slots)
#   ADHD_KEEP_SIM=1   leave the simulator booted after a test run
#   ADHD_STATE_DIR    shared state (default: ~/Library/Caches/ADultingHD-agents)
set -euo pipefail

ROOT=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
cd "$ROOT"

CORES=$(sysctl -n hw.ncpu)
SLOTS=${ADHD_BUILD_SLOTS:-$(( CORES / 6 ))}
[ "$SLOTS" -ge 1 ] || SLOTS=1
JOBS=${ADHD_BUILD_JOBS:-$(( CORES / SLOTS ))}
[ "$JOBS" -ge 1 ] || JOBS=1

STATE_DIR=${ADHD_STATE_DIR:-$HOME/Library/Caches/ADultingHD-agents}
SLOT_DIR="$STATE_DIR/slots"
SIM_DIR="$STATE_DIR/sims"    # one file per created simulator: its checkout path
mkdir -p "$SLOT_DIR" "$SIM_DIR" "$ROOT/build"

# A short, stable id for this checkout, used in the simulator's name.
KEY=$(printf '%s' "$ROOT" | shasum | cut -c1-8)
SIM_NAME="ADultingHD-$KEY ($(basename "$ROOT"))"
SIM_CACHE="$ROOT/build/.sim-udid"

HELD_LOCKS=()
HELD_SLOT=
SIM_TO_SHUTDOWN=
cleanup() {
    if [ -n "$SIM_TO_SHUTDOWN" ]; then
        xcrun simctl shutdown "$SIM_TO_SHUTDOWN" 2>/dev/null || true
    fi
    local lock
    for lock in ${HELD_LOCKS[@]+"${HELD_LOCKS[@]}"} $HELD_SLOT; do
        rm -rf "$lock"
    done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

lock_is_stale() {
    local pid
    pid=$(cat "$1/pid" 2>/dev/null || true)
    [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null
}

# Take the lock directory $1 (mkdir is atomic), labelled $2. Returns 1 if a
# live process holds it; a dead holder's lock is taken over.
try_lock() {
    if mkdir "$1" 2>/dev/null; then
        echo $$ > "$1/pid"
        printf '%s %s\n' "$ROOT" "$2" > "$1/info"
        return 0
    fi
    if lock_is_stale "$1"; then
        rm -rf "$1"
        try_lock "$@"
        return
    fi
    return 1
}

# Hold the lock directory $1 until exit, saying once what we wait for.
wait_lock() {
    local said=false
    until try_lock "$1" "$2"; do
        $said || echo "⏳ Waiting for $(basename "$1"), held by: $(cat "$1/info" 2>/dev/null || echo '?')" >&2
        said=true
        sleep 2
    done
    HELD_LOCKS+=("$1")
}

acquire_slot() {
    local said=false i
    while true; do
        for ((i = 1; i <= SLOTS; i++)); do
            if try_lock "$SLOT_DIR/slot-$i" "$1"; then
                HELD_SLOT="$SLOT_DIR/slot-$i"
                echo "🔧 Build slot $i of $SLOTS ($JOBS jobs): $1" >&2
                return
            fi
        done
        $said || echo "⏳ All $SLOTS build slots are busy; waiting. See: scripts/xc.sh status" >&2
        said=true
        sleep 2
    done
}

# Free the slot once compiling is done, so tests don't keep others waiting.
release_slot() {
    [ -z "$HELD_SLOT" ] || rm -rf "$HELD_SLOT"
    HELD_SLOT=
}

# Print the UDIDs of every simulator named $SIM_NAME.
sim_udids() {
    xcrun simctl list devices -j | python3 -c '
import json, sys
for devices in json.load(sys.stdin)["devices"].values():
    for d in devices:
        if d["name"] == sys.argv[1]:
            print(d["udid"])
' "$SIM_NAME"
}

# Delete simulators made for checkouts that have since been removed.
prune_simulators() {
    local record checkout id
    for record in "$SIM_DIR"/*; do
        [ -f "$record" ] || continue
        checkout=$(cat "$record")
        [ -d "$checkout" ] && continue
        id=$(basename "$record")
        xcrun simctl delete "$id" 2>/dev/null || true
        rm -f "$record"
        echo "🗑  Deleted simulator $id of removed checkout $checkout" >&2
    done
}

# Print the UDID of this checkout's simulator, creating it on first use: an
# iPhone 17 Pro (or the closest iPhone) on the newest runtime the SDK covers.
simulator_udid() {
    local udid
    udid=$(cat "$SIM_CACHE" 2>/dev/null || true)
    if [ -n "$udid" ] && xcrun simctl list devices | grep -q "$udid"; then
        echo "$udid"
        return
    fi
    udid=$(sim_udids | head -1)
    if [ -z "$udid" ]; then
        prune_simulators
        local pick
        pick=$(xcrun simctl list runtimes -j | python3 -c '
import json, re, sys
def version(text):
    return tuple(int(p) for p in re.findall(r"\d+", text)[:2])
sdk = version(sys.argv[1])
runtimes = [r for r in json.load(sys.stdin)["runtimes"]
            if r.get("isAvailable") and r.get("platform", "iOS") == "iOS"]
# Supported runtimes first, newest first, as in pick-iphone-simulator.
runtimes.sort(key=lambda r: (version(r["version"]) <= sdk, version(r["version"])), reverse=True)
preferred = ["iPhone-17-Pro", "iPhone-17", "iPhone-16", "iPhone-15", "iPhone-14"]
for runtime in runtimes:
    types = [t["identifier"] for t in runtime.get("supportedDeviceTypes", [])]
    match = next((t for name in preferred for t in types if t.endswith("." + name)), None)
    if match:
        print(match, runtime["identifier"]); sys.exit()
' "$(xcrun --sdk iphonesimulator --show-sdk-version)")
        [ -n "$pick" ] || { echo "❌ No iOS simulator runtime with an iPhone is installed." >&2; exit 1; }
        # shellcheck disable=SC2086
        udid=$(xcrun simctl create "$SIM_NAME" $pick)
        echo "$ROOT" > "$SIM_DIR/$udid"
        echo "📱 Created simulator $SIM_NAME ($udid)" >&2
    fi
    echo "$udid" > "$SIM_CACHE"
    echo "$udid"
}

# The cache skips generation unless project.yml or the list of files changed.
generate_project() {
    xcodegen generate --use-cache --quiet
}

# xcodebuild with this checkout's DerivedData for $PLATFORM and $DEST.
run_xcodebuild() {
    local cmd=(xcodebuild "$@"
        -project ADultingHD.xcodeproj
        -destination "$DEST"
        -derivedDataPath "$ROOT/build/DerivedData-$PLATFORM"
        -jobs "$JOBS"
        -configuration Debug
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
        -skipPackagePluginValidation -skipMacroValidation)
    if command -v xcbeautify >/dev/null; then
        "${cmd[@]}" 2>&1 | xcbeautify --quiet
    else
        "${cmd[@]}" -quiet
    fi
}

# Compile $1's tests in a slot, then run them with the remaining arguments.
build_and_test() {
    local scheme=$1; shift
    acquire_slot "$COMMAND $PLATFORM"
    run_xcodebuild build-for-testing -scheme "$scheme"
    release_slot
    if [ "$PLATFORM" = ios ]; then
        # Boot only once compiled, so the simulator doesn't fight the compiler.
        xcrun simctl bootstatus "$UDID" -b >/dev/null
        [ -n "${ADHD_KEEP_SIM:-}" ] || SIM_TO_SHUTDOWN=$UDID
    else
        # macOS tests launch the app under one bundle id; run one at a time.
        wait_lock "$STATE_DIR/macos-test" "test macos"
    fi
    run_xcodebuild test-without-building -scheme "$scheme" -parallel-testing-enabled NO "$@"
}

has_only_testing() {
    local arg
    for arg in "$@"; do
        case "$arg" in -only-testing*) return 0 ;; esac
    done
    return 1
}

COMMAND=${1:-}
[ $# -gt 0 ] && shift

case "$COMMAND" in
    build|test)
        PLATFORM=${1:-}
        case "$PLATFORM" in
            ios|macos) shift ;;
            *) echo "❌ Expected ios or macos, got '$PLATFORM'" >&2; exit 2 ;;
        esac
        ;;
    uitest) PLATFORM=ios ;;
esac

if [ -n "${PLATFORM:-}" ]; then
    # A checkout builds one platform at a time into its DerivedData.
    wait_lock "$ROOT/build/.lock-$PLATFORM" "$COMMAND $PLATFORM"
    generate_project
    if [ "$PLATFORM" = ios ]; then
        UDID=$(simulator_udid)
        DEST="platform=iOS Simulator,id=$UDID"
        SCHEME=ADultingHD_iOS
    else
        DEST="platform=macOS,arch=$(uname -m)"
        SCHEME=ADultingHD_macOS
    fi
fi

case "$COMMAND" in
    build)
        acquire_slot "build $PLATFORM"
        run_xcodebuild build -scheme "$SCHEME" "$@"
        ;;
    test)
        if [ "$PLATFORM" = ios ]; then
            has_only_testing "$@" || set -- -only-testing:ADultingHDTests_iOS "$@"
            # The unit-test scheme skips compiling the UI-test target.
            SCHEME=ADultingHD_iOS_UnitTests
        else
            has_only_testing "$@" || set -- -only-testing:ADultingHDTests_macOS "$@"
        fi
        build_and_test "$SCHEME" "$@"
        ;;
    uitest)
        build_and_test ADultingHD_iOS_UITests "$@"
        ;;
    run)
        [ "${1:-}" != -- ] || shift
        [ $# -gt 0 ] || { echo "❌ Usage: scripts/xc.sh run -- <command...>" >&2; exit 2; }
        acquire_slot "run $(basename "$1")"
        "$@"
        ;;
    sim)
        simulator_udid
        ;;
    status)
        echo "$SLOTS build slots, $JOBS jobs each ($CORES cores)"
        for ((i = 1; i <= SLOTS; i++)); do
            lock="$SLOT_DIR/slot-$i"
            if [ -d "$lock" ] && ! lock_is_stale "$lock"; then
                echo "  slot $i: pid $(cat "$lock/pid") $(cat "$lock/info")"
            else
                echo "  slot $i: free"
            fi
        done
        echo "Booted simulators:"
        xcrun simctl list devices booted | grep -E '\(' || echo "  none"
        ;;
    clean)
        for id in $(sim_udids); do
            xcrun simctl delete "$id" && rm -f "$SIM_DIR/$id"
            echo "🗑  Deleted simulator $id"
        done
        rm -rf "$ROOT/build/DerivedData-ios" "$ROOT/build/DerivedData-macos" "$SIM_CACHE"
        echo "🗑  Deleted this checkout's DerivedData"
        ;;
    prune)
        prune_simulators
        ;;
    *)
        # Print the header comment as usage.
        awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
        exit 2
        ;;
esac
