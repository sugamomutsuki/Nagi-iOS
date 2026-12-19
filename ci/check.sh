#!/bin/bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
mkdir -p checks
tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nagi-simulator.XXXXXXXX")
udid=""
bundle=org.nagiplayer.ios
fail() { echo "error: $*" >&2; exit 1; }
trap 'echo "error: simulator check failed on line $LINENO" >&2' ERR

finish() {
  local status=$?
  trap - EXIT ERR
  set +e
  if [[ -n "$udid" ]]; then
    if (( status != 0 )); then
      echo "error: Nagi simulator probe failed"
      xcrun simctl io "$udid" screenshot checks/failure.png
      xcrun simctl spawn "$udid" log show --style compact --last 3m \
        --predicate 'process == "Nagi" OR eventMessage CONTAINS "org.nagiplayer.ios"' \
        > checks/nagi.log 2>&1
      tail -n 120 checks/nagi.log
      for report in "$HOME"/Library/Logs/DiagnosticReports/Nagi*.{ips,crash}; do
        [[ -f "$report" && "$report" -nt "$tmp/run-start" ]] || continue
        cp "$report" checks/
        head -c 12000 "$report"
      done
    fi
    xcrun simctl shutdown "$udid" >/dev/null 2>&1
    xcrun simctl delete "$udid" >/dev/null 2>&1
  fi
  rm -rf "$tmp"
  exit "$status"
}
trap finish EXIT
touch "$tmp/run-start"

# Create a disposable iPhone instead of installing test data on a user's simulator.
xcrun simctl list --json > "$tmp/simulators.json"
python3 - "$tmp/simulators.json" "$(xcrun --sdk iphonesimulator --show-sdk-version)" > "$tmp/selection" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
runtimes = sorted((rt for rt in data["runtimes"] if rt.get("isAvailable")
    and ".SimRuntime.iOS-27-" in rt["identifier"]),
    key=lambda rt: tuple(map(int,rt["version"].split("."))), reverse=True)
options = []
for rt in runtimes:
    types = rt.get("supportedDeviceTypes", [])
    ids = [t["identifier"] for t in types if t["identifier"].split(".")[-1].startswith("iPhone-")]
    if not ids:
        ids = [d["deviceTypeIdentifier"] for d in data["devices"].get(rt["identifier"], [])
               if d.get("isAvailable") and d.get("name","").startswith("iPhone") and d.get("deviceTypeIdentifier")]
    if ids:
        for model in ids:
            rank = (model.endswith(".iPhone-17-Pro"), model.endswith(".iPhone-16-Pro"),
                    "iPhone-Duo" not in model, rt["version"] == sys.argv[2])
            options.append((rank, rt["identifier"], model))
if options:
    _, runtime, preferred = max(options, key=lambda entry: entry[0])
    print(runtime, preferred)
else:
    sys.exit("error: Xcode does not have an available iOS 27 iPhone Simulator runtime.")
PY
read -r runtime model < "$tmp/selection"
echo "Testing on $model with $runtime"
udid=$(xcrun simctl create "Nagi-CI-$$" "$model" "$runtime")
echo "Created $udid. Booting simulator and building simulator target"
xcrun simctl boot "$udid"
xcodebuild -project Nagi.xcodeproj -scheme Nagi -configuration Debug \
  -destination "generic/platform=iOS Simulator" ARCHS=arm64 -derivedDataPath "$tmp/BuildData" \
  -sdk iphonesimulator -quiet build
echo "Waiting for the simulator"
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$tmp/BuildData/Build/Products/Debug-iphonesimulator/Nagi.app"
documents="$(xcrun simctl get_app_container "$udid" "$bundle" data)/Documents"
# The simulator may spend over 40 seconds starting a video encoder on a cold VM.
# A fixed H.264 sample keeps playback and frame tests independent of that service.
mkdir -p "$documents"
cp ci/sunset.mp4 "$documents/.NagiFixture.mp4"
xcrun simctl launch "$udid" "$bundle" -NagiProbe
deadline=$((SECONDS+135))
shot=0
home=0
while (( SECONDS < deadline )); do
  if (( ! home )) && [[ -f "$documents/library.txt" ]]; then
    xcrun simctl io "$udid" screenshot checks/Nagi-library.png
    home=1
  fi
  if (( ! shot )) && [[ -f "$documents/ready.txt" ]]; then
    xcrun simctl io "$udid" screenshot checks/Nagi-player.png
    shot=1
  fi
  for panel in information settings search captions speed options; do
    if [[ -f "$documents/capture-$panel.txt" && ! -s "checks/Nagi-$panel.png" ]]; then
      xcrun simctl io "$udid" screenshot "checks/Nagi-$panel.png"
    fi
  done
  if [[ -s "$documents/probe.txt" ]]; then
    cp "$documents/probe.txt" checks/probe.txt
    cat checks/probe.txt
    echo
    [[ "$(head -c 4 checks/probe.txt)" == PASS ]] || fail "Nagi reported a failed check"
    if (( ! shot )); then
      xcrun simctl io "$udid" screenshot checks/Nagi-player.png
    fi
    exit 0
  fi
  sleep 0.25
done
fail "Timed out after 135 seconds waiting for Documents/probe.txt."
