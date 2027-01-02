#!/bin/bash
# Builds the Mac app with the Tally server inside. Extra arguments go to `swift build`.
#
#   BUNDLE_ID          tech.maxanderson.tally builds the released app. The default, tech.maxanderson.tally.dev, builds
#                      a development app that has its own service, port and data, reads no OpenCode accounts and never
#                      checks for updates.
#   APP_VERSION        Default 0.0.0.
#   CODESIGN_IDENTITY  Default ad-hoc.
#   TALLY_*            Settings for a development app's server, listed in docs/SERVER.md.
set -euo pipefail
cd "$(dirname "$0")/.."
release_id=tech.maxanderson.tally
bundle_id="${BUNDLE_ID:-$release_id.dev}"
version="${APP_VERSION:-0.0.0}"
label="$bundle_id.server"
if [[ "$bundle_id" == "$release_id" ]]; then
  name=Tally
  settings=()
else
  name="Tally Dev"
  state="${TALLY_STATE_DIR:-$HOME/.local/state/$bundle_id}"
  settings=(
    "TALLY_LISTEN=${TALLY_LISTEN:-127.0.0.1:7486}"
    "TALLY_STATE_DIR=$state"
    "TALLY_NAME=${TALLY_NAME:-$name}"
    # A development server must not read or switch real accounts unless someone asks for that.
    "TALLY_OPENCODE_DB=${TALLY_OPENCODE_DB:-$state/opencode.db}"
    "TALLY_OPENCODE_SERVICE=${TALLY_OPENCODE_SERVICE:-$state/opencode-service.json}"
    "TALLY_T3_DIR=${TALLY_T3_DIR:-$state/t3}"
  )
fi

npm --prefix web ci
npm --prefix web run build
work="$PWD/build/work"
rm -rf "$work"
app="$work/$name.app"
mkdir -p "$app/Contents/"{MacOS,Helpers,Resources,Frameworks,Library/LaunchAgents}
# macOS file names ignore case, so the server cannot sit beside the app's own executable as "tally".
server="$app/Contents/Helpers/tally"
APP_VERSION="$version" bash scripts/build-server.sh darwin/arm64 "$server"
swift build -c release --arch arm64 --product TallyMac "$@"
products=.build/arm64-apple-macosx/release
cp "$products/TallyMac" "$app/Contents/MacOS/Tally"
iconset="$work/Tally.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" assets/brand/app.png --out "$iconset/icon_${size}x$size.png" >/dev/null
  sips -z "$((size * 2))" "$((size * 2))" assets/brand/app.png --out "$iconset/icon_${size}x$size@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/Tally.icns"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
cp -R "$products/Sparkle.framework" "$sparkle"
# Sparkle only needs its XPC services in sandboxed apps.
rm -rf "$sparkle/Versions/B/XPCServices" "$sparkle/XPCServices"
if ! otool -l "$app/Contents/MacOS/Tally" | grep -q 'path @executable_path/../Frameworks '; then
  install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/Tally"
fi

info="$app/Contents/Info.plist"
plutil -create xml1 "$info"
put() { plutil -insert "$2" "$3" "$4" "$1"; }
put "$info" CFBundleIdentifier -string "$bundle_id"
put "$info" CFBundleName -string "$name"
put "$info" CFBundleExecutable -string Tally
put "$info" CFBundleIconFile -string Tally
put "$info" CFBundlePackageType -string APPL
put "$info" CFBundleShortVersionString -string "$version"
put "$info" CFBundleVersion -string "$(date -u +%Y%m%d%H%M%S)"
put "$info" LSMinimumSystemVersion -string 26.0
put "$info" LSUIElement -bool true
# Another machine's server may use plain HTTP inside a private network.
put "$info" NSAppTransportSecurity -json '{"NSAllowsArbitraryLoads": true}'
put "$info" NSLocalNetworkUsageDescription -string "Tally connects to the Tally servers on your other machines."
if [[ "$bundle_id" == "$release_id" ]]; then
  put "$info" SUFeedURL -string https://tally.maxanderson.tech/updates/macos/appcast.xml
  put "$info" SUPublicEDKey -string 5E65lPsWGr/XatS/90R5gHIfOkRNhQ+q0M9mRuMpGVU=
  put "$info" SUEnableAutomaticChecks -bool true
fi

agent="$app/Contents/Library/LaunchAgents/$label.plist"
plutil -create xml1 "$agent"
put "$agent" Label -string "$label"
put "$agent" BundleProgram -string Contents/Helpers/tally
put "$agent" ProgramArguments -json '["tally", "serve"]'
put "$agent" RunAtLoad -bool true
put "$agent" KeepAlive -bool true
put "$agent" Umask -integer 63 # 077
put "$agent" EnvironmentVariables -json '{"TALLY_LOG_FILE": "server.log"}'
for setting in ${settings[@]+"${settings[@]}"}; do
  put "$agent" "EnvironmentVariables.${setting%%=*}" -string "${setting#*=}"
done

identity="${CODESIGN_IDENTITY:--}"
sign=(codesign --force --options runtime --sign "$identity")
[[ "$identity" == - ]] || sign+=(--timestamp)
# Inside out: the server and Sparkle's helpers, then the framework, then the app. --deep would sign them all alike.
"${sign[@]}" --identifier "$label" "$server"
"${sign[@]}" "$sparkle/Versions/B/Autoupdate"
"${sign[@]}" "$sparkle/Versions/B/Updater.app"
"${sign[@]}" "$sparkle"
# Library validation only loads a framework signed with the app's own Team ID, and an ad-hoc signature has none,
# so an ad-hoc app would fail in dyld before main. A release signs both with the Developer ID and keeps validation.
app_sign=("${sign[@]}")
[[ "$identity" != - ]] || app_sign+=(--entitlements scripts/ad-hoc.entitlements)
"${app_sign[@]}" "$app"
codesign --verify --strict --deep "$app"

# The finished app replaces the last one in one step, because a service may be running from it.
finished="$PWD/build/$name.app"
rm -rf "$finished"
mv "$app" "$finished"
rm -rf "$work"
printf '%s\n' "$finished"
