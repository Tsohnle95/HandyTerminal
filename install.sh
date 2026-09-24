#!/bin/sh
# HandyTerminal installer -- Hammerspoon + kitty drop-down terminal for macOS.
set -e

HERE=$(cd "$(dirname "$0")" && pwd)
HS_DIR="$HOME/.hammerspoon"
APP="/Applications/Hammerspoon.app"

echo "==> HandyTerminal install"

# 1. Hammerspoon -------------------------------------------------------------
if [ ! -d "$APP" ]; then
  echo "==> downloading Hammerspoon"
  TMP=$(mktemp -d)
  curl -sL -o "$TMP/Hammerspoon.zip" \
    https://github.com/Hammerspoon/hammerspoon/releases/latest/download/Hammerspoon.zip
  unzip -q "$TMP/Hammerspoon.zip" -d "$TMP"
  cp -R "$TMP/Hammerspoon.app" /Applications/
  rm -rf "$TMP"
  echo "    installed /Applications/Hammerspoon.app"
else
  echo "==> Hammerspoon already installed"
fi

# 2. kitty -------------------------------------------------------------------
if [ ! -d "/Applications/kitty.app" ]; then
  echo "!!  kitty is not in /Applications -- install it first:"
  echo "      brew install --cask kitty        (or https://sw.kovidgoyal.net/kitty/)"
fi

# 3. the module --------------------------------------------------------------
mkdir -p "$HS_DIR"
cp "$HERE/hammerspoon/handy_terminal.lua" "$HS_DIR/handy_terminal.lua"
echo "==> copied handy_terminal.lua -> $HS_DIR/"

# 4. init.lua ----------------------------------------------------------------
if [ -f "$HS_DIR/init.lua" ]; then
  if grep -q 'require("handy_terminal")' "$HS_DIR/init.lua"; then
    echo "==> init.lua already loads handy_terminal"
  else
    cp "$HS_DIR/init.lua" "$HS_DIR/init.lua.backup.$(date +%s)"
    printf '\n-- HandyTerminal\nrequire("handy_terminal")\n' >> "$HS_DIR/init.lua"
    echo "==> appended require(\"handy_terminal\") to init.lua (backup kept)"
  fi
else
  cp "$HERE/hammerspoon/init.lua" "$HS_DIR/init.lua"
  echo "==> created $HS_DIR/init.lua"
fi

# 5. launch ------------------------------------------------------------------
open -a Hammerspoon 2>/dev/null || true

echo
echo "==> done. Two things to check:"
echo "    1) Hammerspoon needs Accessibility permission:"
echo "       System Settings > Privacy & Security > Accessibility"
echo "    2) hold \` and scroll down."
