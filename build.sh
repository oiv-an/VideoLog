#!/bin/zsh
# Build VideoDiary.app (release), sign with a fixed certificate, install to /Applications,
# (re)load LaunchAgent pro.ivol.videodiary (autostart at login + restart after crash).
# Usage: ./build.sh
# Stop for good: launchctl bootout gui/$(id -u)/pro.ivol.videodiary
set -euo pipefail
cd "$(dirname "$0")"

# CommandLineTools lack SwiftUI macro plugins (@State) -> use full Xcode toolchain
[[ -d /Applications/Xcode.app ]] && export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build -c release
BIN=".build/release/VideoDiary"
APP="build/VideoDiary.app"
INSTALL="/Applications/VideoDiary.app"
# Same Developer ID as the public releases (release.sh) => macOS keeps camera/mic/location
# permissions across local rebuilds AND in-app updates from GitHub Releases.
SIGN_ID="${SIGN_ID:-Developer ID Application: ivan Olyanskiy (DS7F734RRM)}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VideoDiary"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/models/cb.rnnn "$APP/Contents/Resources/cb.rnnn"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R Resources/*.lproj "$APP/Contents/Resources/" 2>/dev/null || true

if security find-identity -v -p codesigning | grep -qF "\"$SIGN_ID\""; then
  /usr/bin/timeout -k 5 120 codesign --force --options runtime --timestamp \
    --entitlements Resources/VideoLog.entitlements \
    --sign "$SIGN_ID" --identifier pro.ivol.videodiary "$APP"
else
  echo "WARN: identity '$SIGN_ID' not found, ad-hoc signing (permissions may reset)"
  codesign --force --deep --sign - --identifier pro.ivol.videodiary "$APP"
fi
codesign --verify --strict "$APP"
echo "Built: $APP"

# LaunchAgent: start at login + restart after crash/kill (KeepAlive). Always-on app.
LABEL="pro.ivol.videodiary"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

# NEVER restart the app while it records or processes a clip (killing it breaks the .mov).
for PID in $(pgrep -x VideoDiary); do
  if lsof -p "$PID" 2>/dev/null | grep -q "_original.mov" || pgrep -P "$PID" >/dev/null; then
    echo "ABORT: VideoDiary (pid $PID) is recording/processing. Finish the clip, then rerun ./build.sh"
    echo "New build is ready in $APP (not installed)."
    exit 3
  fi
done

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
pkill -x VideoDiary 2>/dev/null || true
sleep 1
rm -rf "$INSTALL"
ditto "$APP" "$INSTALL"
echo "Installed: $INSTALL"

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$INSTALL/Contents/MacOS/VideoDiary</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key>
    <dict><key>SuccessfulExit</key><false/></dict>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardOutPath</key><string>$HOME/Library/Logs/VideoDiary.log</string>
    <key>StandardErrorPath</key><string>$HOME/Library/Logs/VideoDiary.log</string>
</dict>
</plist>
EOF
launchctl bootstrap "$DOMAIN" "$AGENT"
echo "LaunchAgent loaded: $AGENT (app started, auto-restart on)"
