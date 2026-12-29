#!/usr/bin/env bash
# Captures App Store screenshots from ScreenshotTests on one iPhone and one
# iPad simulator, and leaves PNGs in screenshots/<device>/.
#
#   ./scripts/screenshots.sh
#   IPHONE="iPhone 17 Pro" IPAD="iPad Air 13-inch (M3)" ./scripts/screenshots.sh
set -euo pipefail

cd "$(dirname "$0")/.."
IPHONE="${IPHONE:-iPhone 17 Pro Max}"
IPAD="${IPAD:-iPad Pro 13-inch (M5)}"
OUT="screenshots"
RESULTS="$(mktemp -d)"
trap 'rm -rf "$RESULTS"' EXIT

xcodegen generate --quiet
rm -rf "$OUT"

# The UDID of the newest-runtime simulator named $1; a name alone is
# ambiguous when several iOS runtimes are installed.
udid() {
    xcrun simctl list devices available -j | python3 -c '
import json, sys
runtimes = json.load(sys.stdin)["devices"]
matches = [(r, d["udid"]) for r, ds in runtimes.items() if ".iOS-" in r
           for d in ds if d["name"] == sys.argv[1]]
if not matches: sys.exit(f"No available simulator named {sys.argv[1]}")
key = lambda m: [int(x) for x in m[0].rsplit("iOS-", 1)[1].split("-")]
print(max(matches, key=key)[1])' "$1"
}

for device in "$IPHONE" "$IPAD"; do
    echo "📸 $device"
    bundle="$RESULTS/$device.xcresult"
    scripts/xc.sh run -- xcodebuild test -quiet -project ADultingHD.xcodeproj -scheme ADultingHD_iOS \
        -destination "platform=iOS Simulator,id=$(udid "$device")" \
        -only-testing:ADultingHDUITests/ScreenshotTests \
        -resultBundlePath "$bundle" CODE_SIGNING_ALLOWED=NO

    raw="$RESULTS/$device"
    xcrun xcresulttool export attachments --path "$bundle" --output-path "$raw" >/dev/null
    dest="$OUT/$device"
    mkdir -p "$dest"
    # Exported files have UUID names; the manifest maps them to the names
    # ScreenshotTests gave each capture (01_Dashboard, ...).
    python3 - "$raw" "$dest" <<'PY'
import json, shutil, sys
raw, dest = sys.argv[1:]
for test in json.load(open(f"{raw}/manifest.json")):
    for a in test["attachments"]:
        name = a["suggestedHumanReadableName"].split("_0_")[0]
        shutil.copy(f"{raw}/{a['exportedFileName']}", f"{dest}/{name}.png")
PY
done

find "$OUT" -name '*.png' | sort
