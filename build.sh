#!/bin/zsh
# Build VideoDiary.app (release), sign with a fixed certificate, install to /Applications.
# Usage: ./build.sh            build + install
#        ./build.sh --run      build + install + relaunch from /Applications
set -euo pipefail
cd "$(dirname "$0")"

# CommandLineTools lack SwiftUI macro plugins (@State) -> use full Xcode toolchain
[[ -d /Applications/Xcode.app ]] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release
BIN=".build/release/VideoDiary"
APP="build/VideoDiary.app"
INSTALL="/Applications/VideoDiary.app"
# Fixed local code-signing identity (Keychain). Same certificate on every build =>
# macOS keeps camera/mic/location permissions and the login item between rebuilds.
SIGN_ID="${SIGN_ID:-PuntDevCert}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VideoDiary"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/models/cb.rnnn "$APP/Contents/Resources/cb.rnnn"

if security find-identity -v -p codesigning | grep -q "\"$SIGN_ID\""; then
  codesign --force --deep --sign "$SIGN_ID" --identifier pro.ivol.videodiary "$APP"
else
  echo "WARN: identity '$SIGN_ID' not found, ad-hoc signing (permissions may reset)"
  codesign --force --deep --sign - --identifier pro.ivol.videodiary "$APP"
fi
codesign --verify --strict "$APP"
echo "Built: $APP"

pkill -x VideoDiary 2>/dev/null || true
sleep 1
rm -rf "$INSTALL"
ditto "$APP" "$INSTALL"
echo "Installed: $INSTALL"

if [[ "${1:-}" == "--run" ]]; then
  open "$INSTALL"
fi
