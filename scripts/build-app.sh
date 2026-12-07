#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Optional overrides keep parallel builds apart: LAUNCH_BOARD_SCRATCH_PATH (SwiftPM scratch), LAUNCH_BOARD_APP_PATH (output bundle).
SCRATCH="${LAUNCH_BOARD_SCRATCH_PATH:-.build}"
case "$SCRATCH" in /*) ;; *) SCRATCH="$PWD/$SCRATCH" ;; esac   # relative paths are relative to the package root
APP="${LAUNCH_BOARD_APP_PATH:-$PWD/build/Launch Board.app}"
case "$APP" in *.app) ;; *) echo "LAUNCH_BOARD_APP_PATH must end with .app" >&2; exit 2 ;; esac
export CLANG_MODULE_CACHE_PATH="$SCRATCH/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$SCRATCH/swift-cache"
# macOS 26 minimum, Apple Silicon only: one explicit arm64 triple, no Intel or universal build.
TRIPLE="arm64-apple-macosx26.0"
swift build --disable-sandbox -c release --scratch-path "$SCRATCH" --triple "$TRIPLE"
BIN="$(swift build --disable-sandbox -c release --scratch-path "$SCRATCH" --triple "$TRIPLE" --show-bin-path)"
# The bundle is assembled, signed and verified in a staging copy next to $APP and only then swapped in, so a failure
# (for example actool missing without Xcode) leaves an existing signed bundle untouched. The staging copy starts from
# the existing bundle: only the named generated files are written and nothing else in it is removed.
STAGE="$APP.staging"
OLD="$APP.previous"
rm -rf "$STAGE" "$OLD"
trap 'rm -rf "$STAGE"' EXIT
if [ -d "$APP" ]; then ditto "$APP" "$STAGE"; fi
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources" "$STAGE/Contents/Helpers" "$STAGE/Contents/Library/LaunchAgents"
cp "$BIN/LaunchBoard" "$STAGE/Contents/MacOS/LaunchBoard"
cp "$BIN/launchboard-cli" "$STAGE/Contents/Helpers/launchboard"
cp "$BIN/launchboard-collector" "$STAGE/Contents/Helpers/launchboard-collector"
cp Resources/LaunchAgents/dev.launchboard.collector.plist "$STAGE/Contents/Library/LaunchAgents/dev.launchboard.collector.plist"
plutil -lint "$STAGE/Contents/Library/LaunchAgents/dev.launchboard.collector.plist" >/dev/null
# App icon: the hand-written Icon Composer package compiles to Assets.car (layered Liquid Glass icon, CFBundleIconName)
# plus AppIcon.icns (flat fallback, CFBundleIconFile). actool ships with Xcode, not the Command Line Tools alone.
ICON_OUT="$SCRATCH/app-icon"
rm -rf "$ICON_OUT" && mkdir -p "$ICON_OUT/compiled"
xcrun actool "$PWD/Resources/AppIcon/AppIcon.icon" --compile "$ICON_OUT/compiled" --platform macosx --target-device mac \
  --minimum-deployment-target 26.0 --app-icon AppIcon --output-partial-info-plist "$ICON_OUT/partial.plist" \
  --errors --warnings --output-format human-readable-text >"$ICON_OUT/actool.log" \
  || { cat "$ICON_OUT/actool.log" >&2; echo "actool failed. Select a full Xcode 26 or newer installation and check the diagnostics above." >&2; exit 1; }
for f in Assets.car AppIcon.icns; do
  [ -s "$ICON_OUT/compiled/$f" ] || { cat "$ICON_OUT/actool.log" >&2; echo "actool produced no $f" >&2; exit 1; }
  cp "$ICON_OUT/compiled/$f" "$STAGE/Contents/Resources/$f"
done
cat > "$STAGE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Launch Board</string>
<key>CFBundleDisplayName</key><string>Launch Board</string>
<key>CFBundleIdentifier</key><string>dev.launchboard.app</string>
<key>CFBundleExecutable</key><string>LaunchBoard</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.4.0</string>
<key>CFBundleVersion</key><string>21</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
# CFBundleIconFile/CFBundleIconName come from actool's partial plist rather than being repeated here.
/usr/libexec/PlistBuddy -c "Merge \"$ICON_OUT/partial.plist\"" "$STAGE/Contents/Info.plist" >/dev/null
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconName' "$STAGE/Contents/Info.plist")" = AppIcon ] || { echo "icon keys missing from Info.plist" >&2; exit 1; }
plutil -lint "$STAGE/Contents/Info.plist" >/dev/null
for f in "$STAGE/Contents/MacOS/LaunchBoard" "$STAGE/Contents/Helpers/launchboard" "$STAGE/Contents/Helpers/launchboard-collector"; do
  [ "$(lipo -archs "$f")" = "arm64" ] || { echo "not arm64-only: $f" >&2; exit 1; }
done
# Nested code is signed before the bundle that seals it (ad-hoc; Developer ID/notarization is a separate decision).
codesign --force --sign - --identifier dev.launchboard.collector "$STAGE/Contents/Helpers/launchboard-collector"
codesign --force --sign - --identifier dev.launchboard.cli "$STAGE/Contents/Helpers/launchboard"
codesign --force --sign - "$STAGE"
codesign --verify --strict "$STAGE"
# Swap in: the previous bundle is kept until the new one is in place, and restored if the move fails.
if [ -d "$APP" ]; then mv "$APP" "$OLD"; fi
mv "$STAGE" "$APP" || { [ -d "$OLD" ] && mv "$OLD" "$APP"; echo "could not move the new bundle into place" >&2; exit 1; }
rm -rf "$OLD"
codesign --verify --strict "$APP"
printf '%s\n' "$APP"
