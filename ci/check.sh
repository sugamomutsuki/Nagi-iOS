#!/bin/bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."

# Device-only push. Keep manual and ordinary builds on the full check path.
if [[ "${GITHUB_EVENT_NAME:-}" == push && "$(git log -1 --format=%s)" == *"[skip simulator]"* ]]; then
  echo "Skipping simulator checks for this device-only build."
  exit 0
fi

mkdir -p checks
tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nagi-simulator.XXXXXXXX")
udid=""
video_pid=""
stop_recording() {
  if [[ -n "$video_pid" ]]; then
    kill -INT "$video_pid" 2>/dev/null || true
    wait "$video_pid" || cat "$tmp/record.log"
    video_pid=""
  fi
}
bundle=org.nagiplayer.ios
fail() { echo "error: $*" >&2; exit 1; }
trap 'echo "error: simulator check failed on line $LINENO" >&2' ERR

finish() {
  local status=$?
  trap - EXIT ERR
  set +e
  stop_recording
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
echo "Created $udid. Building the simulator target before booting the device"
xcodebuild -project Nagi.xcodeproj -scheme Nagi -configuration Debug \
  -destination "generic/platform=iOS Simulator" ARCHS=arm64 -derivedDataPath "$tmp/BuildData" \
  -sdk iphonesimulator -quiet build
echo "Booting the simulator"
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$tmp/BuildData/Build/Products/Debug-iphonesimulator/Nagi.app"
documents="$(xcrun simctl get_app_container "$udid" "$bundle" data)/Documents"
# The simulator may spend over 40 seconds starting a video encoder on a cold VM.
# A fixed H.264 sample keeps playback and frame tests independent of that service.
mkdir -p "$documents"
cp ci/sunset.mp4 "$documents/.NagiFixture.mp4"
xcrun simctl launch "$udid" "$bundle" -NagiProbe
# The app holds each view until simctl finishes and we clear its marker.
# The single deadline also bounds a stuck view or missing response.
deadline=$((SECONDS+300))
panels=(library information recent settings search search-results after-results search-unfocused search-idle
        after-search recent-return library-return player captions subtitle-settings speed options
        queue-return home-player home-return)
while (( SECONDS < deadline )); do
  for panel in "${panels[@]}"; do
    marker="$documents/capture-$panel.txt"
    if [[ -f "$marker" ]]; then
      xcrun simctl io "$udid" screenshot "checks/Nagi-$panel.png"
      # Settled frames cannot show a brief flash during keyboard dismissal.
      if [[ "$panel" == search ]]; then
        xcrun simctl io "$udid" recordVideo --codec=h264 checks/Nagi-search-cancel.mp4 >"$tmp/record.log" 2>&1 &
        video_pid=$!
      elif [[ "$panel" == after-search ]]; then
        stop_recording
      fi
      rm "$marker"
    fi
  done
  if [[ -s "$documents/probe.txt" ]]; then
    cp "$documents/probe.txt" checks/probe.txt
    cat checks/probe.txt
    echo
    [[ "$(head -c 4 checks/probe.txt)" == PASS ]] || fail "Nagi reported a failed check"
    for panel in "${panels[@]}"; do
      [[ -s "checks/Nagi-$panel.png" ]] || fail "Missing $panel screenshot"
    done
    echo "Checking the search tab with real taps on the same simulator"
    # Capture the actual tab tap, direct field tap and both cancel animations.
    xcrun simctl io "$udid" recordVideo --codec=h264 checks/Nagi-search-taps.mp4 >"$tmp/record.log" 2>&1 &
    video_pid=$!
    xcodebuild test -project Nagi.xcodeproj -scheme Nagi -configuration Debug \
      -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$tmp/BuildData" \
      -only-testing:NagiSearchUITests -parallel-testing-enabled NO -quiet
    stop_recording
    echo "PASS • Search tab selection, re-selection, direct tap and cancellation"
    exit 0
  fi
  sleep 0.25
done
fail "Timed out waiting for Documents/probe.txt."
