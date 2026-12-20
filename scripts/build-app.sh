#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
npm --prefix web ci
npm --prefix web run build
swift build -c release --arch arm64 "$@"
app="$PWD/build/Tally.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp .build/arm64-apple-macosx/release/Tally "$app/Contents/MacOS/Tally"
cp -R .build/arm64-apple-macosx/release/Tally_TallyApp.bundle "$app/Contents/Resources/"
cp -R .build/arm64-apple-macosx/release/Tally_TallyCore.bundle "$app/Contents/Resources/"
rm -rf "$app/Contents/Resources/Web"
cp -R web/dist "$app/Contents/Resources/Web"
cp assets/Tally.icns "$app/Contents/Resources/Tally.icns"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
rm -rf "$sparkle"
cp -R .build/arm64-apple-macosx/release/Sparkle.framework "$sparkle"
# Sparkle only needs its XPC services in sandboxed apps.
rm -rf "$sparkle/Versions/B/XPCServices" "$sparkle/XPCServices"
if ! otool -l "$app/Contents/MacOS/Tally" | grep -q 'path @executable_path/../Frameworks '; then
  install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/Tally"
fi
version="${APP_VERSION:-0.0.0}"
build="$(date -u +%Y%m%d%H%M%S)"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>tech.maxanderson.tally</string>
<key>CFBundleName</key><string>Tally</string>
<key>CFBundleExecutable</key><string>Tally</string>
<key>CFBundleIconFile</key><string>Tally</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>SUFeedURL</key><string>https://tally.maxanderson.tech/updates/macos/appcast.xml</string>
<key>SUPublicEDKey</key><string>5E65lPsWGr/XatS/90R5gHIfOkRNhQ+q0M9mRuMpGVU=</string>
<key>SUEnableAutomaticChecks</key><true/>
</dict></plist>
EOF
identity="${CODESIGN_IDENTITY:--}"
sign=(codesign --force --options runtime --sign "$identity")
[[ "$identity" == - ]] || sign+=(--timestamp)
# Inside out: Sparkle's helpers, then the framework, then the app. --deep would sign them all alike.
"${sign[@]}" "$sparkle/Versions/B/Autoupdate"
"${sign[@]}" "$sparkle/Versions/B/Updater.app"
"${sign[@]}" "$sparkle"
# Library validation only loads a framework signed with the app's own Team ID, and an ad-hoc signature has none,
# so an ad-hoc app would fail in dyld before main. A release signs both with the Developer ID and keeps validation.
app_sign=("${sign[@]}")
[[ "$identity" != - ]] || app_sign+=(--entitlements scripts/ad-hoc.entitlements)
"${app_sign[@]}" "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
