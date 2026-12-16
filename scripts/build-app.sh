#!/bin/bash
# Builds build/XDroid.app. Pass --install to copy it to ~/Applications, register the
# Finder "Send to Android" service, and launch it.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/XDroid.app
swift build -c release
BIN="$(swift build -c release --show-bin-path)/XDroid"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/XDroid"
cp Resources/Info.plist "$APP/Contents/Info.plist"

ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"
swift scripts/make-icon.swift "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Bundle adb as a fallback so the app works on Macs without the Android SDK.
for candidate in "${ANDROID_HOME:-}/platform-tools/adb" "$HOME/Library/Android/sdk/platform-tools/adb" \
                 /opt/homebrew/bin/adb /usr/local/bin/adb; do
  if [[ -x "$candidate" ]]; then
    cp "$(realpath "$candidate")" "$APP/Contents/Resources/adb"
    echo "Bundled adb from $candidate"
    break
  fi
done

codesign --force --deep --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  pkill -x XDroid || true
  rm -rf "$HOME/Applications/XDroid.app"
  cp -R "$APP" "$HOME/Applications/"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$HOME/Applications/XDroid.app"
  /System/Library/CoreServices/pbs -update
  open "$HOME/Applications/XDroid.app"
  echo "Installed to ~/Applications/XDroid.app"
fi
