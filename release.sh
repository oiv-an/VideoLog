#!/bin/zsh
# Public release build of VideoLog: Developer ID signature + hardened runtime + notarization.
# Does NOT install anything and does NOT touch the running app / LaunchAgent.
#
#   ./release.sh            build → sign → DMG → notarize (waits up to ~4.5 min) → staple → zip
#   ./release.sh finish     after a slow notarization: staple DMG + app, make the update zip
#
# Output (dist/):
#   VideoLog-<ver>.dmg                 — installer for people (drag to Applications)
#   VideoLog.dmg                       — same file, fixed name for the "latest" download link
#   VideoLog-<ver>-macOS-arm64.zip     — asset for the in-app updater (GitHub Releases)
# Publishing to GitHub is a separate manual step (gh release create ...).
set -euo pipefail
cd "$(dirname "$0")"
[[ -d /Applications/Xcode.app ]] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

IDENTITY="${IDENTITY:-Developer ID Application: ivan Olyanskiy (DS7F734RRM)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-ivol-notary}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
DIST="dist"
APP="$DIST/VideoLog.app"
DMG="$DIST/VideoLog-$VERSION.dmg"
ZIP="$DIST/VideoLog-$VERSION-macOS-arm64.zip"
T() { /usr/bin/timeout -k 5 "$@"; }

make_zip() {
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Update zip: $ZIP"
}

if [[ "${1:-}" == "finish" ]]; then
  T 60 xcrun stapler staple "$DMG"
  T 60 xcrun stapler staple "$APP"
  make_zip
  cp "$DMG" "$DIST/VideoLog.dmg"
  T 30 spctl -a -vvv "$APP" || true
  exit 0
fi

echo "== Build $VERSION"
T 280 swift build -c release --arch arm64
BIN=".build/arm64-apple-macosx/release/VideoDiary"
[[ -x "$BIN" ]] || BIN=".build/release/VideoDiary"

rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VideoDiary"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/models/cb.rnnn "$APP/Contents/Resources/cb.rnnn"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Resources/*.lproj "$APP/Contents/Resources/" 2>/dev/null || true
# SwiftPM resource bundles of dependencies (if any)
for B in .build/arm64-apple-macosx/release/*.bundle(N); do cp -R "$B" "$APP/Contents/Resources/"; done

echo "== Sign ($IDENTITY)"
T 120 codesign --force --options runtime --timestamp \
  --entitlements Resources/VideoLog.entitlements \
  --identifier pro.ivol.videodiary --sign "$IDENTITY" "$APP"
T 30 codesign --verify --strict --verbose=2 "$APP"

echo "== DMG"
STAGE="$DIST/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/VideoLog.app"
ln -s /Applications "$STAGE/Applications"
T 120 hdiutil create -volname "VideoLog $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
T 60 codesign --force --timestamp --sign "$IDENTITY" "$DMG"

echo "== Notarize (profile $NOTARY_PROFILE)"
if T 280 xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 270s; then
  T 60 xcrun stapler staple "$DMG"
  T 60 xcrun stapler staple "$APP"
  make_zip
  T 30 spctl -a -vvv "$APP" || true
  # Unversioned copy → permanent link .../releases/latest/download/VideoLog.dmg (README button)
  cp "$DMG" "$DIST/VideoLog.dmg"
  echo "Done: $DMG + $DIST/VideoLog.dmg + $ZIP"
else
  echo "Notarization not finished yet. Check: xcrun notarytool history --keychain-profile $NOTARY_PROFILE"
  echo "When status is Accepted, run: ./release.sh finish"
  exit 4
fi
