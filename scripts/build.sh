#!/bin/bash
# Build FulinShot.app with SwiftPM (no Xcode needed), sign it, optionally install.
#
#   scripts/build.sh            # release build -> build/FulinShot.app
#   scripts/build.sh --install  # ...and replace /Applications/FulinShot.app, then launch
#   CONFIG=debug scripts/build.sh
#
# Signing uses the "FulinShot Local Signing" self-signed identity from the login
# keychain so macOS privacy permissions (Screen Recording, etc.) survive rebuilds.
# Falls back to ad-hoc signing (permissions then reset on every build).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="FulinShot"
BUNDLE_ID="com.fulinlabs.fulinshot"
VERSION="$(cat VERSION)"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"
CONFIG="${CONFIG:-release}"
SIGN_IDENTITY="${SIGN_IDENTITY:-FulinShot Local Signing}"
OUT="${OUT:-$ROOT/build}"
ENTITLEMENTS="${ENTITLEMENTS:-Resources/FulinShot.entitlements}"
# Extra swiftc flags, e.g. SWIFT_FLAGS="-Xswiftc -DFULINSHOT_BENCH" (see scripts/bench/run.sh)
SWIFT_FLAGS="${SWIFT_FLAGS:-}"
APP="$OUT/$APP_NAME.app"
XPC="$APP/Contents/XPCServices/fulinshotOCR.xpc"

echo "▸ swift build ($CONFIG)"
swift build -c "$CONFIG" $SWIFT_FLAGS --product FulinShot
swift build -c "$CONFIG" $SWIFT_FLAGS --product OCRService
BIN="$(swift build -c "$CONFIG" $SWIFT_FLAGS --show-bin-path)"

echo "▸ assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$XPC/Contents/MacOS"

cp "$BIN/FulinShot" "$APP/Contents/MacOS/$APP_NAME"
cp "$BIN/OCRService" "$XPC/Contents/MacOS/fulinshotOCR"

# Resources: localizations + images. (No asset catalog: actool needs full Xcode.)
cp -R Resources/*.lproj "$APP/Contents/Resources/"
cp Resources/Images/* "$APP/Contents/Resources/"
iconutil -c icns Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

# App Info.plist = Resources/Info.plist + the keys Xcode used to generate.
PLIST="$APP/Contents/Info.plist"
cp Resources/Info.plist "$PLIST"
pb() { /usr/libexec/PlistBuddy -c "$1" "$PLIST" >/dev/null; }
pb "Add :CFBundleExecutable string $APP_NAME"
pb "Add :CFBundleIdentifier string $BUNDLE_ID"
pb "Add :CFBundleName string $APP_NAME"
pb "Add :CFBundleDisplayName string $APP_NAME"
pb "Add :CFBundlePackageType string APPL"
pb "Add :CFBundleShortVersionString string $VERSION"
pb "Add :CFBundleVersion string $BUILD_NUMBER"
pb "Add :CFBundleIconFile string AppIcon"
pb "Add :CFBundleIconName string AppIcon"
pb "Add :CFBundleDevelopmentRegion string en"
pb "Add :CFBundleInfoDictionaryVersion string 6.0"
pb "Add :LSMinimumSystemVersion string 26.0"
pb "Add :LSUIElement bool true"
pb "Add :NSPrincipalClass string NSApplication"
pb "Add :NSHighResolutionCapable bool true"

XPLIST="$XPC/Contents/Info.plist"
cp Resources/OCRService-Info.plist "$XPLIST"
xb() { /usr/libexec/PlistBuddy -c "$1" "$XPLIST" >/dev/null; }
xb "Add :CFBundleExecutable string fulinshotOCR"
xb "Add :CFBundleIdentifier string $BUNDLE_ID.ocr"
xb "Add :CFBundleName string fulinshotOCR"
xb "Add :CFBundleDisplayName string $APP_NAME Text Recognition"
xb "Add :CFBundlePackageType string XPC!"
xb "Add :CFBundleShortVersionString string $VERSION"
xb "Add :CFBundleVersion string $BUILD_NUMBER"
xb "Add :CFBundleInfoDictionaryVersion string 6.0"
xb "Add :LSMinimumSystemVersion string 26.0"

echo "▸ signing"
if security find-identity -p codesigning | grep -q "\"$SIGN_IDENTITY\""; then
  ID="$SIGN_IDENTITY"
else
  echo "  (identity '$SIGN_IDENTITY' not found — ad-hoc signing)"
  ID="-"
fi
# The quick OCR service is the same binary under its own bundle ID, so it runs
# as a separate process next to the accurate one (see QuickOCRClient.swift).
QUICK_XPC="$APP/Contents/XPCServices/fulinshotOCRQuick.xpc"
cp -R "$XPC" "$QUICK_XPC"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID.ocr-quick" "$QUICK_XPC/Contents/Info.plist"
codesign --force --options runtime --sign "$ID" "$XPC"
codesign --force --options runtime --sign "$ID" "$QUICK_XPC"
codesign --force --options runtime --sign "$ID" \
  --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"
echo "✓ built $APP ($VERSION, $BUILD_NUMBER)"

if [[ "${1:-}" == "--install" ]]; then
  echo "▸ installing to /Applications"
  osascript -e "quit app \"$APP_NAME\"" >/dev/null 2>&1 || true
  pkill -x "$APP_NAME" 2>/dev/null || true
  sleep 1
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP" "/Applications/$APP_NAME.app"
  open "/Applications/$APP_NAME.app"
  echo "✓ installed and launched /Applications/$APP_NAME.app"
fi
