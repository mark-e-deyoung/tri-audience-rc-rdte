#!/usr/bin/env bash
# Owned, disposable fixture simulator only. No account, enrollment, or other app access.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ "$(uname -s)" != Darwin ]] || ! command -v xcodebuild >/dev/null || ! command -v xcrun >/dev/null || ! command -v python3 >/dev/null; then
    echo "HOLD: macOS/Xcode/Simulator and Python 3 required" >&2
    exit 77
fi
echo "AT-03 simulator venue:"
xcodebuild -version
# Select an installed available iOS runtime >=16 and available iPhone device type,
# without hardcoding the moving default hosted image.
result_dir="${AT03_RESULT_DIR:-$root/results}"
mkdir -p "$result_dir"
run_dir="$(mktemp -d "$result_dir/run.XXXXXX")"
xcrun simctl list runtimes -j > "$run_dir/runtimes.json"
xcrun simctl list devicetypes -j > "$run_dir/devicetypes.json"
selection="$(python3 - "$run_dir" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
r = [x for x in json.load(open(p/'runtimes.json'))['runtimes']
     if x.get('isAvailable') and '.iOS-' in x.get('identifier','')
     and int(x.get('version','0').split('.')[0]) >= 16]
if not r:
    sys.exit('HOLD: no installed available iOS Simulator runtime >=16')
r.sort(key=lambda x: tuple(int(i) for i in x['version'].split('.')), reverse=True)
t = [x for x in json.load(open(p/'devicetypes.json'))['devicetypes']
     if x.get('name','').startswith('iPhone') and 'identifier' in x]
if not t:
    sys.exit('HOLD: no iPhone simulator device type')
# Prefer a matching modern iPhone type; fail closed if create rejects compatibility.
preferred = ('iPhone 16', 'iPhone 15', 'iPhone 14', 'iPhone 17')
d = next((x for n in preferred for x in t if x['name'] == n), t[-1])
print(r[0]['identifier'])
print(d['identifier'])
PY
)" || { echo "HOLD: runtime selection failed" >&2; exit 77; }
runtime="$(sed -n '1p' <<<"$selection")"
dtype="$(sed -n '2p' <<<"$selection")"
device=""
cleanup() {
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
device="$(xcrun simctl create "Local Practice Fixture $(basename "$run_dir")" "$dtype" "$runtime")" || {
    echo 'HOLD: selected simulator runtime/device creation failed' >&2
    exit 77
}
printf 'runtime=%s\ndeviceType=%s\nfixtureSimulator=%s\n' "$runtime" "$dtype" "$device" > "$run_dir/venue.txt"
echo "AT-03 evidence directory $run_dir"
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
xcodebuild -project "$root/PracticeApp.xcodeproj" -scheme PracticeApp \
    -configuration Debug -destination "id=$device" \
    -derivedDataPath "$run_dir/derived" -resultBundlePath "$run_dir/PracticeApp.xcresult" \
    -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test \
    2>&1 | tee "$run_dir/xcodebuild.log"
echo "AT-03 candidate tests completed. Inspect xcresult and log before any acceptance."
echo "Audio TTS/STT, virtual audio endpoints, VoiceOver experience, real-device and participant acceptance are not tested here."
