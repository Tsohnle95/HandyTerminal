#!/bin/sh
# HandyTerminal installer -- Hammerspoon + a drop-down terminal for macOS.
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

# 2. the terminal the drop lives in ------------------------------------------
# Default driver: kitty -- but NOT your kitty.  The drop owns a clone of the
# kitty bundle under its own bundle id, which is what makes it safe to hide the
# whole app while parked: hiding it can never touch a kitty window you opened
# yourself, and a New Window from inside the drop lands in the clone, not in
# your kitty.  The clone reads your own ~/.config/kitty/kitty.conf, so the drop
# matches your kitty (theme, opacity, blur, font) -- and it is frameless, which
# Terminal.app can never be.
# Re-run this after a kitty upgrade: the clone is re-made to match.
KITTY_APP="/Applications/kitty.app"
DROP_APP="/Applications/HandyKitty.app"
if [ -d "$KITTY_APP" ]; then
  KVER=$(plutil -extract CFBundleShortVersionString raw "$KITTY_APP/Contents/Info.plist" 2>/dev/null || echo "?")
  DVER=$(plutil -extract CFBundleShortVersionString raw "$DROP_APP/Contents/Info.plist" 2>/dev/null || echo "")
  if [ ! -d "$DROP_APP" ] || [ "$KVER" != "$DVER" ]; then
    echo "==> creating $DROP_APP (clone of kitty $KVER, own app identity)"
    rm -rf "$DROP_APP"
    cp -Rc "$KITTY_APP" "$DROP_APP" 2>/dev/null || cp -R "$KITTY_APP" "$DROP_APP"
    P="$DROP_APP/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string com.tssohnle.handykitty "$P"
    plutil -replace CFBundleName -string HandyKitty "$P"
    plutil -insert CFBundleDisplayName -string HandyKitty "$P" 2>/dev/null || \
      plutil -replace CFBundleDisplayName -string HandyKitty "$P"
    codesign --force --deep --sign - "$DROP_APP" >/dev/null 2>&1 || \
      echo "    note: ad-hoc re-sign failed; the clone usually runs anyway"
  else
    echo "==> $DROP_APP is up to date (kitty $KVER)"
  fi
else
  echo "==> kitty.app not found: the kitty driver needs it."
  echo "    Alternatively use Terminal.app: set driver = \"terminal\", app ="
  echo "    \"Terminal\", and ownApp = false so other Terminal windows stay protected."
  echo "    Terminal.app needs no install; the module covers its title bar."
fi

# 3. the module --------------------------------------------------------------
mkdir -p "$HS_DIR"
cp "$HERE/hammerspoon/handy_terminal.lua" "$HS_DIR/handy_terminal.lua"
echo "==> copied handy_terminal.lua -> $HS_DIR/"

# 4. the frosted Terminal.app profile (terminal driver only) ------------------
# HandyTerminal.terminal is a Terminal.app settings profile (Catppuccin
# colours, background opacity 0.6, blur).  The kitty driver does not need it --
# there the drop wears your own kitty config -- but importing it is harmless
# and keeps `driver = "terminal"` a one-line switch.
# Terminal imports the profile when the file is opened, and puts up a window
# for it; that window is closed again -- but only if it is a NEW window that
# really carries the profile, never an existing window of yours and never the
# drop itself.
PROFILE="$HERE/hammerspoon/HandyTerminal.terminal"
if [ -f "$PROFILE" ]; then
  BEFORE=$(osascript -e 'tell application "Terminal" to get id of every window' 2>/dev/null | tr -d ' ' | tr ',' ' ')
  open -a Terminal "$PROFILE" 2>/dev/null || true
  sleep 2
  for id in $(osascript -e 'tell application "Terminal" to get id of every window' 2>/dev/null | tr -d ' ' | tr ',' ' '); do
    case " $BEFORE " in *" $id "*) continue ;; esac
    name=$(osascript -e "tell application \"Terminal\" to return name of current settings of window id $id" 2>/dev/null || true)
    if [ "$name" = "HandyTerminal" ]; then
      osascript -e "tell application \"Terminal\" to do script \"exit\" in window id $id" >/dev/null 2>&1 || true
      sleep 1
      osascript -e "tell application \"Terminal\" to close window id $id" >/dev/null 2>&1 || true
    fi
  done
  echo "==> imported the HandyTerminal profile (frosted panel) into Terminal.app"
else
  echo "==> HandyTerminal.terminal not found; the drop keeps Terminal's default profile"
fi

# 5. init.lua ----------------------------------------------------------------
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

# 6. launch ------------------------------------------------------------------
open -a Hammerspoon 2>/dev/null || true

echo
echo "==> done. Three things to check:"
echo "    1) Hammerspoon needs Accessibility permission:"
echo "       System Settings > Privacy & Security > Accessibility"
echo "    2) with the default kitty driver there is no permission prompt at all"
echo "       (the drop is launched as a plain process).  Only the \"terminal\""
echo "       driver needs Automation consent the first time it runs:"
echo "       \"Hammerspoon\" wants to control \"Terminal\" -- click Allow."
echo "    3) hold \` and scroll down."
