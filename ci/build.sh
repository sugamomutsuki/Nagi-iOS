#!/bin/bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."

fail() { echo "error: $*" >&2; exit 1; }
trap 'echo "error: iPhone build failed on line $LINENO" >&2' ERR

# Share toolchain selection with the simulator step on hosted runners.
# Read both output lines before matching. An early-exiting grep can break xcodebuild's pipe.
is_xcode_27() {
  local report
  report="$(xcodebuild -version)" || return 1
  grep -Eq '^Xcode 27([.]|$)' <<< "$report"
}
if ! is_xcode_27; then
  for dev in /Applications/Xcode*27*.app/Contents/Developer; do
    [[ -d "$dev" ]] || continue
    export DEVELOPER_DIR="$dev"
    if is_xcode_27; then
      if [[ -n "${GITHUB_ENV:-}" ]]; then
        printf 'DEVELOPER_DIR=%s\n' "$dev" >> "$GITHUB_ENV"
      fi
      break
    fi
  done
fi
version=$(xcodebuild -version)
echo "$version"
grep -Eq '^Xcode 27([.]|$)' <<< "$version" || fail "Xcode 27 is required."
sdk=$(xcrun --sdk iphoneos --show-sdk-version)
echo "iPhoneOS SDK $sdk"
[[ "$sdk" == 27.* ]] || fail "Expected an iPhoneOS 27 SDK."

tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nagi-device.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

# Run the persistence, seek and parser checks on the build host itself.
check_swift() {
  local name="$1"
  shift
  xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library \
    -target "$(uname -m)-apple-macosx14.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    "$@" "ci/$name.swift" -o "$tmp/$name"
  "$tmp/$name"
}
check_swift HistoryChecks Nagi/Library/VideoLibrary.swift Nagi/Player/SubtitleFiles.swift
check_swift SeekChecks Nagi/Player/PlaybackProgress.swift Nagi/Player/EndMode.swift
check_swift SubtitleChecks Nagi/Player/SubtitleParser.swift

xcodebuild -project Nagi.xcodeproj -scheme Nagi -configuration Release \
  -destination 'generic/platform=iOS' -sdk iphoneos -derivedDataPath "$tmp/BuildData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  -quiet build

app="$tmp/BuildData/Build/Products/Release-iphoneos/Nagi.app"
info="$app/Info.plist"
[[ -x "$app/Nagi" ]] || fail "Missing Nagi iPhone executable"
[[ -s "$app/Assets.car" ]] || fail "Missing compiled AppIcon.icon asset catalog"
[[ ! -e "$app/embedded.mobileprovision" && ! -e "$app/_CodeSignature" ]] || fail "Expected unsigned build"
plutil -lint "$info"
property() { /usr/libexec/PlistBuddy -c "Print :$1" "$info"; }
[[ "$(property CFBundleIdentifier)" == org.nagiplayer.ios ]] || fail "Bundle identifier mismatch"
[[ "$(property CFBundleShortVersionString)" == 1.1.21 ]] || fail "Version mismatch"
[[ "$(property CFBundleVersion)" == 24 ]] || fail "Build number mismatch"
[[ "$(property UIBackgroundModes:0)" == audio ]] || fail "Background audio is disabled"
[[ "$(property UIFileSharingEnabled)" == true ]] || fail "Files sharing is disabled"
[[ "$(property LSSupportsOpeningDocumentsInPlace)" == true ]] || fail "Open-in-place support is disabled"
for direction in Portrait LandscapeLeft LandscapeRight; do
  [[ "$(property UISupportedInterfaceOrientations)" == *"UIInterfaceOrientation$direction"* ]] || fail "Missing orientation $direction"
done
[[ "$(property DTPlatformName)" == iphoneos ]] || fail "Incorrect platform"
[[ "$(property CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName)" == AppIcon ]] || fail "Missing AppIcon in Info.plist"
xcrun lipo "$app/Nagi" -verify_arch arm64
xcrun otool -L "$app/Nagi" > "$tmp/libraries.txt"
grep -Fq 'NowPlaying.framework/' "$tmp/libraries.txt" || fail "Missing system Now Playing framework"
echo "Verified org.nagiplayer.ios 1.1.21, arm64, AppIcon, Now Playing, background audio, Files sharing, open in place"
if xcrun assetutil --info "$app/Assets.car" > "$tmp/assets.json"; then
  grep -E '"(Name|AssetType)"' "$tmp/assets.json" | sed -n '1,25p' || true
fi

mkdir -p "$tmp/Payload" output
ditto --norsrc --noextattr --noqtn "$app" "$tmp/Payload/Nagi.app"
ipa="output/Nagi-1.1.21-unsigned.ipa"
(cd "$tmp" && /usr/bin/zip -qry Nagi.ipa Payload)
unzip -tq "$tmp/Nagi.ipa"
mv "$tmp/Nagi.ipa" "$ipa"
shasum -a 256 "$ipa"
