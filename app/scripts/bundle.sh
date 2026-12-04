#!/bin/sh
# Build HandyTerminal.app.
#
# A .app bundle is not optional: without one, macOS refuses to activate the
# process, so the panel opens but never becomes key (no keyboard focus).
# Usage: sh app/scripts/bundle.sh [--install]

set -eu

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
APP="$ROOT/target/HandyTerminal.app"
BIN="$APP/Contents/MacOS/handy-terminal"

PATH="$HOME/.cargo/bin:$PATH"
export PATH
cargo build --release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.tssohnle.handyterminal</string>
  <key>CFBundleName</key><string>HandyTerminal</string>
  <key>CFBundleDisplayName</key><string>HandyTerminal</string>
  <key>CFBundleExecutable</key><string>handy-terminal</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

cp "$ROOT/target/release/handy-terminal" "$BIN"

# A test bundle uses its own identifier so LaunchServices (and the app's own
# single-instance guard) can tell it apart from the installed copy.
if [ -n "${HT_BUNDLE_ID:-}" ]; then
  sed -i '' "s/com\.tssohnle\.handyterminal/$HT_BUNDLE_ID/" "$APP/Contents/Info.plist"
fi

# Optional test config (demo/exec/log/gesture_test/tabs_test); must be in the
# bundle before signing so the signature stays valid.
if [ -f "$ROOT/test.conf" ]; then
  mkdir -p "$APP/Contents/Resources"
  cp "$ROOT/test.conf" "$APP/Contents/Resources/test.conf"
fi

# A stable signing identity keeps the TCC grants (Accessibility + Input
# Monitoring) valid across rebuilds. Ad-hoc signing changes the cdhash every
# build and forces the user to re-grant. Fall back to ad-hoc if the identity
# is missing.
SIGN_ID="${HT_SIGN_ID:-SnapNote Local Signing}"
if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "$SIGN_ID"; then
  codesign --force --deep --sign "$SIGN_ID" "$APP" >/dev/null 2>&1 || \
    codesign --force --deep --sign - "$APP" >/dev/null 2>&1
else
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || \
    echo "warning: ad-hoc signing failed; accessibility/TCC identity may reset" >&2
fi

echo "$APP"

if [ "${1:-}" = "--install" ]; then
  # The app is a background agent with no Dock icon; kill only the installed
  # copy so the replacement can start (a second instance exits by design).
  pkill -f "/Applications/HandyTerminal.app/Contents/MacOS/handy-terminal" 2>/dev/null || true
  sleep 0.4
  rm -rf /Applications/HandyTerminal.app
  cp -R "$APP" /Applications/HandyTerminal.app
  # Keep the same identity as the build; ad-hoc here would silently invalidate
  # the user's TCC grants on every install.
  codesign --force --deep --sign "$SIGN_ID" /Applications/HandyTerminal.app >/dev/null 2>&1 || true
  echo "/Applications/HandyTerminal.app"
fi
