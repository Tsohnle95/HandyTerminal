#!/bin/sh
# HandyTerminal installer -- Hammerspoon + a Terminal.app drop-down terminal
# for macOS.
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

# 2. the terminal app --------------------------------------------------------
# The drop lives in Terminal.app, which ships with macOS -- nothing to install.
# (Or point `app` in the config at another terminal you do not otherwise use.)
echo "==> using Terminal.app (built into macOS)"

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
echo "==> done. Three things to check:"
echo "    1) Hammerspoon needs Accessibility permission:"
echo "       System Settings > Privacy & Security > Accessibility"
echo "    2) the first time the drop opens, macOS will ask"
echo "       \"Hammerspoon\" wants to control \"Terminal\" -- click Allow"
echo "       (or grant it beforehand under Privacy & Security > Automation)."
echo "    3) hold \` and scroll down."
