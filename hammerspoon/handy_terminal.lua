-- handy_terminal.lua -- a drop-down terminal for macOS, for Hammerspoon.
--
--   hold ` + scroll down    -> the panel slides open from the top edge
--   hold ` + scroll up      -> the panel slides closed to the top edge
--   tap ` alone             -> types a normal backtick
--   cmd+alt+`               -> toggle the panel (fallback)
--
-- The panel is a real Terminal.app window running M.cfg.command in the
-- window's own shell.  It survives being parked: pull it down, use it, send it
-- back up, and the session is waiting exactly as you left it.
--
-- ---------------------------------------------------------------------------
-- ARCHITECTURE (v4 -- rebuilt for smoothness; read this before editing)
--
-- * Both drivers animate height with the top edge pinned.  Kitty cannot move
--   above the usable screen edge: macOS clamps its y position there, turning
--   a whole-window slide into a no-op.  Its exact-pixel height animation clips
--   and reveals the existing terminal contents as the panel moves.
--
-- * EVERY frame write is INSTANT: all setFrame calls pass an explicit duration
--   of 0.  Hammerspoon's default (hs.window.animationDuration = 0.2s) makes
--   each setFrame run its own 0.2s easing animation which the next write
--   cancels and restarts -- at 60fps that is 30+ overlapping animations per
--   slide: the window smears, lags, teleports and never lands.  We also set
--   hs.window.animationDuration = 0 globally as a second line of defence.
--
-- * Terminal quantizes its window height to whole character ROWS (measured
--   step ~15-16px, floor ~124-160px depending on profile and display scale).
--   Writing arbitrary pixel heights gets rounded by the app, which makes the
--   motion an uneven staircase.  So the module MEASURES the row lattice
--   (floor + step, per screen -- display scale changes row pixels) while the
--   window is hidden, and animates in exact lattice values only: every write
--   is a clean row step, evenly spaced, landing exactly on the open height
--   and exactly on the floor.
--
-- * Screen changes are SNAPPED, never animated: when the panel opens on a new
--   monitor the window is moved to the target geometry in one instant write
--   while the app is still hidden.  Both drivers then glide only height.
--
-- * GEOMETRY READBACKS ARE UNTRUSTED (learned the hard way): while the app is
--   hidden, AX frame reads can come back as (0,0,0,0) or as stale values, and
--   a single bad read used to poison the saved lattice to floor=0 -- after
--   which every retract became a zero-motion no-op (the window did not
--   shrink, it just vanished: "it teleports").  Rules, enforced in code:
--     - never probe while the app is hidden (unhide first, re-hide after);
--     - a readback below MIN_PLAUSIBLE_H (80px) is INVALID: ignore it, never
--       let it reach the lattice or the glide endpoints;
--     - a measured lattice must pass sanity checks (floor 80..400, step
--       5..45) or it is discarded in favour of the previous known-good one;
--     - never write a height below the validated floor.
--
-- * ONE HOLD CAN ISSUE REPEATED DIRECTIONAL COMMANDS: scrolling down requests
--   show and scrolling up requests hide, so the user can change direction
--   without releasing the backtick. Trackpad momentum events are swallowed
--   without becoming commands; otherwise inertia could reverse a slide.
--
-- * TERMINAL'S FOREGROUND COMMAND IS FROZEN DURING VISIBLE RESIZING (v4.3).
--   A height glide sends many resize notifications; freezing the safe command
--   keeps Terminal's rendered buffer static until the window is parked. Kitty
--   must keep its command live: its TUI needs to redraw with the Kitty grid at
--   each height, and stopping it leaves blank frames. Kitty restores its full
--   height while hidden after close. Terminal resumes after parking. A freeze
--   older than FREEZE_MAX_AGE is released by show/hide, watchdog, and
--   module-load recovery (the freeze is persisted).
--
-- * THE FREEZE MUST NOT STOP THE LOGIN SHELL'S OWN CHILD (v4.4).  Stopping
--   that process is a trap: the shell sees its own child stop, treats it as
--   a suspended job, takes the tty back and re-prompts -- and the SIGCONTed
--   process now sits in a BACKGROUND process group, so it is stopped again
--   (SIGTTOU) on its first write and never resumes.  The drop is left on a
--   shell prompt with the agent stuck in `T`, indistinguishable from a
--   crash.  Two things guard against that: the config runs the command under
--   a small wrapper (/bin/zsh -c "hermes; :"), which gives the shell a
--   direct child that never stops and leaves the real command freezable; and
--   resolveFg() only marks a target safe when the parent chain from one ps
--   call proves it sits BELOW that direct child.  An unwrapped command
--   therefore loses only the freeze (the glide repaints a little), never the
--   session.
--
-- * THE WINDOW WEARS A TERMINAL PROFILE (v4.4).  M.cfg.profile is applied to
--   the freshly spawned tab (try/end try: an unimported profile is simply
--   ignored).  The repo ships "HandyTerminal.terminal", a frosted panel
--   matching the kitty look (Catppuccin palette, 0.6 background alpha,
--   blur), imported once by install.sh.  Look only: nothing depends on it.
--
-- * THE SYSTEM TITLE BAR IS COVERED, NOT REMOVED (v4.5).  A Terminal window
--   always carries the system title bar: traffic lights and a centred title,
--   on an opaque strip whose colour is fixed by the system appearance.
--   Terminal offers no way to hide it -- no setting, no profile key, no
--   scripting property, no menu item -- and the window cannot be parked above
--   the usable-area top to tuck the bar behind the menu bar (measured: a
--   write of y = top-28 reads back as y = top).  So the module covers it with
--   a canvas strip exactly the height of the bar, filled with the bar's own
--   colour (measured #1C1B22 in dark mode): same colour as what it hides, so
--   the cover is invisible and the only thing that disappears is the chrome.
--   It is shown only while the drop's own window is focused -- when
--   autoHideOnBlur is disabled, a panel can sit open while the user works
--   elsewhere, and an always-on strip would then float over that window.
--
-- * THE DROP OWNS A KITTY (v5.0).  Terminal.app cannot be made frameless --
--   its title bar can only be covered (v4.5, below) -- so the default driver
--   is a kitty the drop OWNS: a CLONE of the kitty bundle under its own
--   bundle id (/Applications/HandyKitty.app, made by install.sh), which gives
--   it a separate app identity.  That is the whole trick behind "kitty look
--   without hijacking my kitty": the clone reads your own
--   ~/.config/kitty/kitty.conf (theme, opacity, blur, font -- the drop IS the
--   kitty look), while hs.application:hide() on it hides nothing but the drop.
--   Your daily kitty is a different app, its windows are never touched, and a
--   New Window opened from inside the drop lands in the drop's app, not in
--   yours.
--
-- * THE KITTY DRIVER HAS NO ROW LATTICE, NO APPLESCRIPT, NO CHROME (v5.2).
--   Kitty accepts exact pixel heights. The live TUI redraws as the panel
--   animates between collapsed and open height with the top edge pinned. Its
--   default resize redraw debounce is as long as this glide, so M.spawn forces
--   it to zero after user kittyOpts. On close it shrinks, hides the app, and
--   restores full height while hidden. The command stays live during both
--   visible transitions. The window is frameless
--   (hide_window_decorations=yes in kittyOpts), so there is no title bar and
--   the chrome shield never shows.  The spawn is a plain process launch of
--   the clone binary (no Apple Events or Automation permission), and the tty
--   comes from one ps call that walks down from the app pid to the first
--   descendant owning a pty.
--
-- * The app is only ever hidden when every visible window in it is the
--   drop's.  If you (or anything else) open another Terminal window, the
--   module will not sweep or hide it; the drop parks without the app hide.
--
-- * The gesture path does no logging and no system-wide window sweeps: all
--   window lookups are scoped to the drop's own app (a cached object), the
--   watchdog does cheap reads, and trace() keeps to an in-memory ring.
--
-- * EVERY timer is retained in `keep`.  An unreferenced hs.timer object can be
--   garbage collected and then simply stops firing -- measured: a 5s watchdog
--   died silently after ~45s.  Use after()/every() below, never the bare
--   hs.timer calls.
--
-- Why Terminal.app and not kitty: making the panel "gone" works by hiding its
-- whole application, so the panel has to own its app.  Terminal.app is
-- otherwise unused here, so the drop can own it without ever touching any
-- other terminal's windows.  (Point `app` at another terminal in the config
-- if that changes; the module only ever manipulates the window whose title
-- matches `title` -- a window it spawned is identified by id even before its
-- title lands, and a lone window with no readable title is treated as ours
-- as a last resort.)
--
-- Configuration: edit M.cfg below, or create
-- ~/.hammerspoon/handy_terminal_config.lua returning a table of overrides.

local M = {}

-- ------------------------------------------------------------------ config --
M.cfg = {
  -- ----------------------------------------------------------------- driver --
  -- What the drop runs in.
  --   "kitty"    -- a kitty the drop OWNS: a clone of your kitty bundle under
  --                 its own app identity (install.sh makes it), frameless and
  --                 frosted by your own kitty config.  Hiding it while parked
  --                 can never touch a kitty window you opened yourself.
  --   "terminal" -- Terminal.app, which cannot be made frameless: the module
  --                 covers its title bar instead (coverTitlebar below).
  driver   = "kitty",
  -- the app the drop owns (kitty driver: "HandyKitty"; terminal: "Terminal")
  app      = "HandyKitty",
  -- driver "kitty": the clone's binary.  NOT your daily kitty -- this is the
  -- separate bundle install.sh creates (cp -Rc /Applications/kitty.app,
  -- re-identified, ad-hoc signed); re-run install.sh after a kitty upgrade.
  kittyBin = "/Applications/HandyKitty.app/Contents/MacOS/kitty",
  -- driver "kitty": options for the drop window, on top of your own
  -- kitty.conf (which the clone reads, so theme/opacity/blur/font match your
  -- kitty exactly). M.spawn adds numbered path titles and Cmd+1-9 tab
  -- navigation, keeps the bar at the top and visible with one tab, and
  -- disables resize debounce. It preserves tab_bar_style from kitty.conf so
  -- custom tab_bar.py renderers (and their extra panels) remain active.
  -- Frameless, no close confirmation, and quit when the last window closes.
  kittyOpts = { "hide_window_decorations=yes", "confirm_os_window_close=0",
                "update_check_interval=0", "macos_quit_when_last_window_closed=yes" },
  -- every window in the app is the drop's (true for the clone; false for
  -- Terminal.app, which is shared with windows you open yourself)
  ownApp   = true,
  -- kitty driver: when `command` exits, hand the window back to an
  -- interactive login shell instead of letting it close.  Ctrl+C in the TUI
  -- then leaves you at a prompt where `hermes` can be run again -- the
  -- behaviour Terminal.app's `do script` always had (its window is the
  -- login shell, so the command finishes and the prompt is still there).
  -- false = the window closes together with the command.
  shellOnExit = true,
  -- The command to run inside the drop's window.  "" gives a plain shell.
  -- It runs in the window's LOGIN shell, so the PATH from ~/.zshrc applies,
  -- and when the command exits you are left at a shell prompt in the window.
  command = "hermes",
  -- Start the shell here instead of inheriting Hammerspoon's working directory.
  workingDirectory = os.getenv("HOME") or "/",

  -- driver "terminal": the Terminal.app profile the drop window is switched
  -- to right after it is created ("" leaves Terminal's default profile
  -- alone).  The repo ships hammerspoon/HandyTerminal.terminal -- a frosted
  -- panel matching the kitty look (Catppuccin palette, background opacity
  -- 0.6, blur) -- imported once by install.sh or `open
  -- hammerspoon/HandyTerminal.terminal`.  A profile that is not installed is
  -- ignored: the drop keeps the default look.  Unused by the kitty driver.
  profile = "HandyTerminal",

  -- driver "terminal": cover Terminal's own title bar (traffic lights +
  -- window title) with a same-coloured strip so the drop reads as one clean
  -- frosted surface.  Only ever active in dark mode (the cover matches the
  -- dark chrome tone).  Meaningless for kitty: there is nothing to cover.
  coverTitlebar = true,

  -- window
  title        = "HandyTerminal",
  heightFraction = 0.45,  -- open height as a fraction of the usable screen height
  minHeight    = 280,     -- px, floor for the open height
  maxHeight    = 560,     -- px, ceiling for the open height (0 = no ceiling)
  collapsedHeight = 24,   -- px collapse height for Kitty; fallback floor
                           -- guess for Terminal's lattice probe

  -- motion. Both drivers glide window height; Kitty accepts exact pixels,
  -- while Terminal.app uses its measured row lattice.
  slide        = 0.30,    -- seconds for the panel slide in / out
  stepInterval = 0.016,   -- glide tick (16ms = 60fps).  Terminal writes are skipped
                          -- when the lattice value has not changed, so the
                          -- real write cadence is about one per row step.
  maxStep      = 0.08,    -- never advance more than this fraction
                          -- in one frame: a loaded machine slows the slide
                          -- instead of collapsing it into a jump.
  autoHideOnBlur = true,  -- retract when the panel loses focus
  freezeSlide  = true,    -- Terminal.app only: SIGSTOP the safe foreground
                          -- command during visible resizing, then resume.
  prerender    = 0.08,    -- seconds: let the hidden Kitty window settle at its
                          -- full open size before shrinking and revealing it;
                          -- Terminal pre-renders its open size before glide.

  -- input
  keycode      = 50,      -- ` / ~ on a US layout
  scrollThreshold = 1,    -- minimum accumulated delta per direction before a command
  flip         = false,   -- true if down/up feel inverted on your setup

  -- which screen the drop lives on: "focused" (the screen of the window you
  -- are working in), "mouse" (the screen under the pointer), "primary" (menu
  -- bar screen)
  screen       = "focused",

  -- diagnostics (leave off for daily use)
  frameTrace   = false,   -- record per-frame write+readback during glides
  logDebug     = false,   -- also write trace lines to the system log
}

-- user overrides: ~/.hammerspoon/handy_terminal_config.lua
do
  local path = (hs.configdir or (os.getenv("HOME") .. "/.hammerspoon")) .. "/handy_terminal_config.lua"
  local ok, user = pcall(dofile, path)
  if ok and type(user) == "table" then
    for k, v in pairs(user) do M.cfg[k] = v end
  end
end

-- No hs.window operation may animate on its own: every visible frame is
-- written explicitly by the glide.  (See ARCHITECTURE above.)
hs.window.animationDuration = 0

local logger = hs.logger.new("handy_terminal", "info")
local function trace(fmt, ...)
  local s
  if select("#", ...) > 0 then s = string.format(fmt, ...) else s = fmt end
  M.trace[#M.trace + 1] = string.format("%.0f  %s", hs.timer.secondsSinceEpoch() % 100000, s)
  while #M.trace > 200 do table.remove(M.trace, 1) end
  if M.cfg.logDebug then logger.i(s) end
end
M.trace = {}

local MQ = 0x48414E4459 -- "HANDY" marker for our own synthetic key events
local SPAWN_KEY = "handy_terminal_last_spawn"
local LATTICE_KEY = "handy_terminal_lattice"
local TTY_KEY = "handy_terminal_tty"
local FREEZE_KEY = "handy_terminal_frozen"

-- Retained timer helpers.  An unreferenced hs.timer object can be garbage
-- collected and then simply stops firing (measured: the 5s watchdog died
-- silently after ~45s).  Every timer the module creates is anchored in `keep`
-- until it fires (one-shots) or for the life of the config (repeating).
local keep = {}
local function after(d, fn)
  local t
  t = hs.timer.doAfter(d, function() keep[t] = nil fn() end)
  keep[t] = true
  return t
end
local function every(d, fn)
  local t = hs.timer.doEvery(d, fn)
  keep[t] = true
  return t
end

-- ------------------------------------------------------- app-scoped helpers --
-- hs.window.allWindows() is a SYSTEM-WIDE accessibility sweep (tens to
-- hundreds of ms on a busy machine).  Everything here works from the drop's
-- own application object instead: a handful of windows, sub-millisecond.
local appCache
local function currentApp()
  if appCache then
    local ok, running = pcall(function() return appCache:isRunning() end)
    if ok and running then return appCache end
    appCache = nil
  end
  appCache = hs.application.get(M.cfg.app)
  return appCache
end

local function appWindows()
  local app = currentApp()
  if not app then return {} end
  local ok, wins = pcall(function() return app:allWindows() end)
  return (ok and wins) or {}
end

-- A geometry readback below this is not physical for a terminal window: while
-- the app is hidden, AX can report (0,0,0,0) (measured).  Such a read is
-- INVALID and must never reach the lattice, the glide endpoints or a decision.
-- Terminal's window minimum is ~124-160px, but kitty shrinks to a few pixels
-- (measured: 1px is accepted), so the floor of "plausible" follows the driver.
local MIN_PLAUSIBLE_H = 80
local function minPlausibleH()
  return (M.cfg.driver == "kitty") and 4 or MIN_PLAUSIBLE_H
end

-- validated readback: the window's height, or nil when untrustworthy
local function frameH(w)
  if not w then return nil end
  local ok, f = pcall(function() return w:frame() end)
  if not ok or not f or type(f.h) ~= "number" then return nil end
  if f.h < minPlausibleH() then return nil end
  return f.h
end

function isOurs(w)
  if not w then return false end
  local a = w:application()
  if not a or a:name() ~= M.cfg.app then return false end
  -- the clone is the drop's own app: every window in it is ours (this is also
  -- what makes the parked hide safe -- hiding the app can only ever hide the
  -- drop).  Terminal.app is shared, so there the title decides.
  if M.cfg.ownApp then return true end
  local ok, t = pcall(function() return w:title() end)
  local readable = ok and type(t) == "string" and t ~= ""
  if readable then return t:find(M.cfg.title, 1, true) ~= nil end
  -- Fallback, title unreadable: the drop owns this app, so when the app has
  -- exactly one window that window is ours -- a first-run consent prompt can
  -- hold the title-setting Apple Event's reply hostage for a long time while
  -- the window it created already exists on screen.  Only for an *unreadable*
  -- title: a readable foreign title must never be adopted (it is almost
  -- always a window you opened yourself).
  local wins
  local ok2 = pcall(function() wins = a:allWindows() end)
  return (ok2 and wins and #wins == 1) and true or false
end

-- true when the app has a VISIBLE window that is not ours; minimized foreign
-- windows do not count (hiding the app leaves them minimized and unharmed)
local function foreignVisible(app, ours)
  local ok, wins = pcall(function() return app:allWindows() end)
  if not ok or not wins then return true end -- unknown: stay conservative
  for _, x in ipairs(wins) do
    if not isOurs(x) and x ~= ours then
      local okm, min = pcall(function() return x:isMinimized() end)
      if not okm then min = false end
      if not min then
        local okv, vis = pcall(function() return x:isVisible() end)
        if not okv then vis = true end
        if vis then return true end
      end
    end
  end
  return false
end

-- Hide the drop's application -- but only when nothing of the user's is
-- visible inside it, so a terminal window opened by anything else is never
-- swept away.  Returns true when the app ends up hidden (the hide itself is
-- asynchronous: AXHidden settles a moment after the call).
local function hideAppIfOurs(app, ours)
  if not app then return false end
  local okh, h = pcall(function() return app:isHidden() end)
  if okh and h then return true end
  if foreignVisible(app, ours) then
    trace("not hiding %s: a foreign window is visible", M.cfg.app)
    return false
  end
  pcall(function() app:hide() end)
  return true
end

local function ensureAppVisible()
  local app = currentApp()
  if not app then return false end
  local okh, hid = pcall(function() return app:isHidden() end)
  if okh and hid then
    pcall(function() app:unhide() end)
    return true -- was hidden; caller may re-hide
  end
  return false
end

-- ------------------------------------------------------- glide freeze (v4.3) --
-- Freeze Terminal's foreground process for its visible glide. Kitty must keep
-- its command live so the TUI can redraw as its pixel grid changes.
-- See the ARCHITECTURE note: without it the app repaints once per row change
-- (the "flashing input").  All of this is async and off the gesture path.
-- (ps moved to /bin on current macOS -- do not hardcode /usr/bin/ps)
local PS_BIN = (hs.fs.attributes("/bin/ps") and "/bin/ps") or "/usr/bin/ps"
local FREEZE_MAX_AGE = 2.0
M.fgz = nil            -- { pid = N, at = epoch } while the app is stopped
local fgCache          -- { pid = N, comm = ..., at = epoch }

local function kill_async(sig, pid)
  if not pid then return end
  local t = hs.task.new("/bin/kill", function() end, { sig, tostring(pid) })
  pcall(function() t:start() end)
  keep[t] = true
end

local function thawNow(why)
  if not M.fgz then return end
  local pid = M.fgz.pid
  M.fgz = nil
  pcall(function() hs.settings.set(FREEZE_KEY, nil) end)
  kill_async("-CONT", pid)
  trace("thaw %d (%s)", pid, why or "?")
end

local function thawStale()
  if M.fgz and (hs.timer.secondsSinceEpoch() - M.fgz.at) > FREEZE_MAX_AGE then
    thawNow("stale")
  end
end

local function thawSavedFreeze(why)
  local saved = hs.settings.get(FREEZE_KEY)
  if type(saved) ~= "table" or not saved.pid then return end
  pcall(function() hs.settings.set(FREEZE_KEY, nil) end)
  kill_async("-CONT", saved.pid)
  trace("thaw %d (%s)", saved.pid, why or "recovery")
end

-- Find the foreground process on the drop's tty.  The tty is resolved once
-- through Terminal's scripting interface (slow -- only ever called from the
-- idle watchdog or at load), then cached in hs.settings; the pid is refreshed
-- from `ps` (fast, async).
local function resolveFg()
  local tty = hs.settings.get(TTY_KEY)
  if not tty or tty == "" then
    -- escape locally: asEscape lives further down the file and is not in
    -- scope here
    local esc = function(s) return (tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"')) end
    local script = string.format(
      "osascript -e 'tell application \"%s\"' " ..
      "-e 'repeat with w in windows' " ..
      "-e 'if (name of w contains \"%s\") then return tty of selected tab of w' " ..
      "-e 'end repeat' -e 'return \"\"' -e 'end tell'",
      esc(M.cfg.app), esc(M.cfg.title))
    local t = hs.task.new("/bin/sh", function(code, out)
      out = tostring(out or ""):gsub("%s+$", "")
      if out ~= "" and out:find("tty", 1, true) then
        hs.settings.set(TTY_KEY, out)
        resolveFg()
      end
    end, { "-c", script })
    pcall(function() t:start() end)
    keep[t] = true
    return
  end
  -- One ps call answers everything: who is on the tty, who is in the
  -- foreground (stat "+"), who is the session leader (stat "s" -- the `login`
  -- process), and the parent chain (needed for the safety rule below).
  --
  -- Target = the DEEPEST foreground process: with the wrapper both the
  -- wrapper and the command sit in the foreground process group, and the one
  -- worth freezing is the command -- the newer, higher pid.  Compare pids
  -- explicitly rather than trusting ps output order.
  --
  -- Safety: stopping a process that IS the login shell's own child is the
  -- trap the v4.4 header note describes -- the stop is survivable, the
  -- resume is not.  Safe exactly when the target's GRANDPARENT is not the
  -- session leader: true one or more levels below the shell's direct child
  -- (the wrapper), true for the shell itself, false for an unwrapped
  -- command.  When the chain cannot be established the target stays marked
  -- unsafe: no freeze, but the session always survives.
  local t = hs.task.new(PS_BIN, function(code, out)
    local parent, target, leader = {}, nil, nil
    for line in tostring(out or ""):gmatch("[^\n]+") do
      local p, pp, stat, c = line:match("^%s*(%d+)%s+(%d+)%s+(%S+)%s+(.*)$")
      if p then
        p, pp = tonumber(p), tonumber(pp)
        parent[p] = pp
        if stat:find("s", 1, true) then leader = p end
        if stat:find("+", 1, true) and (not target or p > target.pid) then
          target = { pid = p, comm = c }
        end
      end
    end
    if not target then return end
    local g1 = parent[target.pid]
    if M.cfg.driver == "kitty" then
      -- kitty's shape is login/shell (the session leader) -> wrapper ->
      -- command, so "the grandparent is not the leader" would reject the
      -- command (its GRANDparent IS the leader).  What must never be stopped
      -- is the leader's DIRECT child -- the interactive shell would see its
      -- own child stop, reclaim the tty and re-prompt -- so a kitty target is
      -- accepted only two or more levels below the leader.  The config's
      -- wrapper puts the command exactly there; a bare command stays
      -- unfrozen, as in terminal mode.
      target.safe = (leader ~= nil) and (target.pid ~= leader)
                    and (g1 ~= nil) and (g1 ~= leader)
    else
      target.safe = (leader ~= nil) and (g1 ~= nil) and (parent[g1] ~= leader)
    end
    target.at = hs.timer.secondsSinceEpoch()
    fgCache = target
  end, { "-t", tty:gsub("^/dev/", ""), "-o", "pid=,ppid=,stat=,comm=" })
  pcall(function() t:start() end)
  keep[t] = true
end

local function freezeNow()
  if M.cfg.driver == "kitty" or M.cfg.freezeSlide == false then return false end
  thawStale()
  local pid = fgCache and fgCache.pid
  if not pid then resolveFg() return false end
  -- only freeze targets whose resume is proven safe (see resolveFg); an
  -- unwrapped command costs the freeze, never the session
  if fgCache.safe ~= true then
    trace("freeze skipped for pid %d (resume not provably safe -- see the command in the config)", pid)
    return false
  end
  M.fgz = { pid = pid, at = hs.timer.secondsSinceEpoch() }
  pcall(function() hs.settings.set(FREEZE_KEY, M.fgz) end)
  kill_async("-STOP", pid)
  trace("freeze %d", pid)
  return true
end

-- --------------------------------------------------------------- screen math --
local function screenFor()
  if M.cfg.screen == "mouse" then
    return hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
  elseif M.cfg.screen == "primary" then
    return hs.screen.primaryScreen() or hs.screen.mainScreen()
  end
  local w = hs.window.focusedWindow()
  if w and not isOurs(w) then
    local s = w:screen()
    if s then return s end
  end
  -- nothing useful to follow: stay where we already are, else follow the mouse
  return M.screen or hs.mouse.getCurrentScreen() or hs.screen.mainScreen()
end

-- The 5s watchdog and the hold key keep a fresh answer in M.screenHint so the
-- slide can start without an accessibility query in front of it.
local function freshScreen()
  local now = hs.timer.secondsSinceEpoch()
  if M.screenHint and M.hintAt and (now - M.hintAt) <= 1.5 then return M.screenHint end
  M.screenHint, M.hintAt = screenFor(), now
  return M.screenHint
end

-- the drop hangs from the top of the usable area (below the menu bar) and
-- spans the full width of the display
local function geom(scr)
  scr = scr or freshScreen()
  local full, usable = scr:fullFrame(), scr:frame()
  local openH = math.floor(usable.h * M.cfg.heightFraction)
  openH = math.max(openH, M.cfg.minHeight)
  if M.cfg.maxHeight and M.cfg.maxHeight > 0 then openH = math.min(openH, M.cfg.maxHeight) end
  local L = M.lattice[tostring(scr:id())]
  return { x = full.x, w = full.w, top = usable.y, openH = openH,
           lat = L, collapsedH = (L and L.floor) or math.max(1, M.cfg.collapsedHeight or 3) }
end

-- ------------------------------------------------------------- row lattice ---
-- Terminal snaps window height to whole character rows.  The lattice is
-- {floor, step}: floor = the smallest height the app accepts, step = one row.
-- Measured empirically while the window is hidden (invisible), cached per
-- screen (display scale changes row pixels), refreshed at every park.
M.lattice = {}
do
  -- Kitty does not use the Terminal row lattice. Loading it here would add
  -- irrelevant Terminal row sizes to the Kitty driver's hidden geometry.
  local ok, saved = false, nil
  if M.cfg.driver ~= "kitty" then
    ok, saved = pcall(function() return hs.settings.get(LATTICE_KEY) end)
  end
  if ok and type(saved) == "table" then
    -- sanity-filter whatever was on disk: a corrupted save (floor=0) must not
    -- survive a reload
    for k, v in pairs(saved) do
      if type(v) == "table" and type(v.floor) == "number" and type(v.step) == "number"
         and v.floor >= MIN_PLAUSIBLE_H and v.floor <= 400 and v.step >= 5 and v.step <= 45 then
        M.lattice[k] = v
      end
    end
  end
end

local function saveLattice()
  pcall(function() hs.settings.set(LATTICE_KEY, M.lattice) end)
end

-- forward declaration: the chrome shield lives further down (it needs
-- findWindow), and the lattice probe -- which appears earlier -- asks it to
-- keep the title bar covered during its brief visible moments.
local syncShield

-- Probe the lattice for `w` on screen `scr`.  ALWAYS with the app visible:
-- hidden-app geometry reads are unreliable (measured: they return (0,0,0,0)),
-- and a single bad read used to poison the lattice to floor=0, after which
-- every retract was a zero-motion no-op ("it teleports").  Probe writes at
-- or below the floor cause no visible change; a re-probe is rare (first run,
-- font change, or a failed sanity check) and at most blips one row.
local function probeLattice(scr, w)
  local key = scr and scr:id() and tostring(scr:id()) or "?"
  local prev = M.lattice[key]
  local rehide = ensureAppVisible()
  -- the probe briefly makes the app visible: keep the chrome covered while it
  -- is (syncShield decides from the window's actual state)
  if syncShield then syncShield(w) end
  local full, usable = scr:fullFrame(), scr:frame()
  local x, top, wd = full.x, usable.y, full.w
  local function req(h)
    w:setFrame({ x = x, y = top, w = wd, h = h }, 0)
    local f = w:frame()
    return (f and f.h) or h
  end
  local floor = req(1)                -- app clamps to its own minimum
  local step, base
  local last = floor
  for i = 1, 40 do
    local v = req(math.floor(floor) + i)
    if v ~= last then
      step = v - last
      base = last
      break
    end
    last = v
  end
  local plausible = type(floor) == "number" and floor >= MIN_PLAUSIBLE_H and floor <= 400
                    and type(step) == "number" and step >= 5 and step <= 45
  if not plausible then
    trace("lattice probe implausible (floor=%s step=%s): keeping previous",
      tostring(floor), tostring(step))
    if prev and prev.floor then w:setFrame({ x = x, y = top, w = wd, h = prev.floor }, 0) end
    if rehide then local a = currentApp() if a then pcall(function() a:hide() end) end end
    if syncShield then syncShield(w) end
    return prev
  end
  local L = { floor = math.floor(floor), step = step, base = math.floor(base or floor), at = os.time() }
  M.lattice[key] = L
  saveLattice()
  req(L.floor)
  if rehide then local a = currentApp() if a then pcall(function() a:hide() end) end end
  if syncShield then syncShield(w) end
  trace("lattice %s: floor=%d step=%d", key, L.floor, L.step)
  return L
end

local function latticeFor(scr)
  return scr and scr:id() and M.lattice[tostring(scr:id())] or nil
end

-- snap a requested height to the nearest lattice value (clamped to fit)
local function snapH(L, h, lo, hi)
  if not (L and L.step and L.step > 0) then return h end
  local k = math.floor((h - L.floor) / L.step + 0.5)
  local v = L.floor + k * L.step
  if v < lo then v = lo elseif v > hi then v = hi end
  return v
end

-- ------------------------------------------------------------ the terminal --
local cache
local spawnBefore -- window ids present just before our last spawn
local function findWindow()
  if cache then
    local ok, alive = pcall(function() return cache:frame() ~= nil and isOurs(cache) end)
    if ok and alive then return cache end
  end
  for _, w in ipairs(appWindows()) do
    if isOurs(w) then cache = w return w end
  end
  cache = nil
end

-- ------------------------------------------------------------ chrome shield --
-- See the v4.5 architecture note: Terminal's title bar cannot be removed, so
-- it is covered with a canvas strip in the bar's own colour.  The strip is
-- deliberately NOT mouse-transparent: it eats clicks in its area, which means
-- the traffic lights underneath it stay unclickable (an invisible close
-- button under the user's pointer is a trap) and the window cannot be dragged
-- by a bar nobody can see anymore.  It never activates: clickActivating(false)
-- keeps focus on the terminal.
local shield
local TITLEBAR_H_FALLBACK = 32

local function ensureShield()
  if shield then return shield end
  local c = hs.canvas.new({ x = 0, y = 0, w = 10, h = 10 })
  c[1] = {
    type = "rectangle",
    action = "fill",
    fillColor = { red = 0x1C / 255, green = 0x1B / 255, blue = 0x22 / 255 },
  }
  c:level(hs.canvas.windowLevels.normal + 1) -- above the window, below the menu bar
  c:clickActivating(false)
  shield = c
  M.shield = c -- retained: an unreferenced canvas is collected and dies
  return shield
end

local function hideShield()
  if shield then pcall(function() shield:hide() end) end
end

-- Height of Terminal's title bar: the content area's top edge minus the
-- window's top edge, read from Accessibility.  Only trustworthy while the
-- window is VISIBLE (hidden-app AX frames lie -- see the architecture note);
-- nil means "keep the fallback".
local function measureTitlebarH(w)
  local okw, el = pcall(function() return hs.axuielement.windowElement(w) end)
  if not okw or not el then return nil end
  local okf, f = pcall(function() return w:frame() end)
  if not okf or not f or type(f.y) ~= "number" then return nil end
  local okc, kids = pcall(function() return el:attributeValue("AXChildren") end)
  if not okc or type(kids) ~= "table" then return nil end
  for _, c in ipairs(kids) do
    local okr, role = pcall(function() return c:attributeValue("AXRole") end)
    if okr and role == "AXSplitGroup" then
      local okk, cf = pcall(function() return c:attributeValue("AXFrame") end)
      if okk and type(cf) == "table" and type(cf.y) == "number" then
        local d = math.floor(cf.y - f.y + 0.5)
        if d >= 10 and d <= 80 then return d end -- sanity band
      end
    end
  end
  return nil
end

-- Decide from the window's ACTUAL state whether the cover belongs on screen.
-- `force` skips the focus test for the paths that are focusing the window
-- themselves (focus() lands a beat after the call).  Cheap: a handful of
-- attribute reads, called on state changes only, never per frame.
function syncShield(w, force)
  if M.cfg.driver ~= "terminal" then hideShield() return end -- kitty: no chrome at all
  if M.cfg.coverTitlebar == false then hideShield() return end
  if M.darkUI == nil then
    local ok, style = pcall(function() return hs.host.interfaceStyle and hs.host.interfaceStyle() end)
    M.darkUI = ok and (tostring(style) == "Dark")
  end
  if not M.darkUI then hideShield() return end -- light chrome: no cover for it
  w = w or findWindow()
  if not w then hideShield() return end
  local app = currentApp()
  if app then
    local okh, hid = pcall(function() return app:isHidden() end)
    if okh and hid then hideShield() return end
  end
  local okv, vis = pcall(function() return w:isVisible() end)
  if not okv or not vis then hideShield() return end
  if not force then
    -- the drop's cover is only correct while the drop is really in front:
    --  * another app in front means the bar area belongs to THAT app's window,
    --    and an always-on strip would be drawn across its top edge;
    --  * another of the app's own windows in front means the same thing for
    --    that window.
    local fa = hs.application.frontmostApplication()
    local okn, fname = pcall(function() return fa and fa:name() end)
    if not okn or fname ~= M.cfg.app then hideShield() return end
    local fw = hs.window.focusedWindow()
    local okid, id = pcall(function() return w:id() end)
    if not (fw and okid and id and fw:id() == id) then hideShield() return end
  end
  local okf, f = pcall(function() return w:frame() end)
  if not okf or not f then hideShield() return end
  local s = ensureShield()
  s:frame({ x = f.x, y = f.y, w = f.w, h = M.titlebarH or TITLEBAR_H_FALLBACK })
  if not s:isShowing() then s:show() end
end
M.syncShield = syncShield -- for M.debug()/manual inspection

-- Focus events are not synchronous with the activation they describe: an app
-- that was just activated reports as frontmost a beat later, and a re-check
-- fired too early concludes "not us" and leaves the cover off.  So every
-- trigger re-evaluates on a small ladder instead of once.
local function syncSoon()
  after(0.05, function() syncShield() end)
  after(0.35, function() syncShield() end)
  after(0.90, function() syncShield() end)
end

local function asEscape(s)
  return (s:gsub("\\", "\\\\"):gsub('"', '\\"'))
end

-- Cache the tty of a SPECIFIC window (by id).  The generic resolution in
-- resolveFg() picks the first window carrying the drop's title, which is the
-- wrong window the moment more than one exists -- and after a respawn it can
-- still pick the stale one, leaving the freeze (and the kill path) aimed at a
-- tty that no longer belongs to the drop.  Called at adoption, where the
-- window is known exactly.
local function resolveTtyFor(win)
  if M.cfg.driver == "kitty" then
    -- No AppleScript on this path either: one ps call, walking down from the
    -- app's pid to the first descendant that owns a pty.  kitty's shape is
    -- kitty -> login/shell (the session leader, ttysNNN) -> the command, so
    -- the first hit is the shell's tty, which is the tty every process in the
    -- window shares.
    local app = currentApp()
    local root = app and app:pid()
    if not root then return end
    local t = hs.task.new(PS_BIN, function(code, out)
      local kids, ttyOf = {}, {}
      for line in tostring(out or ""):gmatch("[^\n]+") do
        local p, pp, tty = line:match("^%s*(%d+)%s+(%d+)%s+(%S+)")
        if p then
          p, pp = tonumber(p), tonumber(pp)
          ttyOf[p] = tty
          kids[pp] = kids[pp] or {}
          kids[pp][#kids[pp] + 1] = p
        end
      end
      local queue, seen = { root }, {}
      while #queue > 0 do
        local pid = table.remove(queue, 1)
        if not seen[pid] then
          seen[pid] = true
          local tty = ttyOf[pid]
          if tty and tty ~= "??" and tty ~= "-" then
            hs.settings.set(TTY_KEY, "/dev/" .. tty)
            resolveFg()
            return
          end
          for _, k in ipairs(kids[pid] or {}) do queue[#queue + 1] = k end
        end
      end
    end, { "-eo", "pid=,ppid=,tty=" })
    pcall(function() t:start() end)
    keep[t] = true
    return
  end
  local okid, id = pcall(function() return win:id() end)
  if not okid or not id then return end
  local script = string.format(
    "osascript -e 'tell application \"%s\" to return tty of selected tab of window id %d'",
    asEscape(M.cfg.app), id)
  local t = hs.task.new("/bin/sh", function(code, out)
    out = tostring(out or ""):gsub("%s+$", "")
    if out ~= "" and out:find("tty", 1, true) then
      hs.settings.set(TTY_KEY, out)
      resolveFg()
    end
  end, { "-c", script })
  pcall(function() t:start() end)
  keep[t] = true
end

local spawnTimer
local function watchForNewWindow(tries)
  tries = tries or 0
  local found, newborn
  for _, w in ipairs(appWindows()) do
    if not newborn then
      local okid, id = pcall(function() return w:id() end)
      if okid and spawnBefore and id and not spawnBefore[id] then newborn = w end
    end
    if not found and isOurs(w) then found = w end
  end
  found = newborn or found
  if found then
    if spawnTimer then spawnTimer:stop() spawnTimer = nil end
    spawnBefore = nil
    cache = found
    -- the tty cache must follow THIS window, not whichever one carries the
    -- title first (see resolveTtyFor)
    resolveTtyFor(found)
    local gm = geom(M.screen or M.screenHint or screenFor())
    -- Give the window its full size FIRST, while everything is still in plain
    -- sight (the command starts in a full-height grid; spawned one row tall,
    -- its startup output scrolls away), measure the Terminal row lattice
    -- while the app is still visible (hidden reads lie), and only then hide
    -- the app -- the window and all of this become invisible from here on.
    found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = gm.openH }, 0)
    -- measure the title bar height while the window is VISIBLE (hidden-app AX
    -- frames lie) and let the cover hide the chrome from the very first frame
    -- (terminal driver only: a kitty window has no title bar to cover)
    if M.cfg.driver == "terminal" then
      M.titlebarH = measureTitlebarH(found) or M.titlebarH
    end
    syncShield(found)
    local scr = M.screen or M.screenHint or screenFor()
    if M.cfg.driver == "terminal" and not latticeFor(scr) then
      probeLattice(scr, found)
    end
    hideAppIfOurs(found:application(), found)
    trace("drop terminal is up; settling before parking")
    after(2.0, function()
      if M.state == "hidden" then
        found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = gm.openH }, 0)
      end
    end)
    -- Let a TUI cold start settle at full size before parking.  Kitty keeps
    -- that full-size grid while hidden; Terminal is parked at its measured
    -- row floor after the command has settled.
    after(6.0, function()
      if M.state ~= "hidden" then return end
      if M.cfg.driver == "kitty" then
        if hideAppIfOurs(found:application(), found) then hideShield() end
        trace("settled; kitty full-size grid stays hidden")
        return
      end
      local L = latticeFor(scr)
      if not L then L = probeLattice(scr, found) end
      local floor = (L and L.floor) or gm.collapsedH
      found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floor }, 0)
      local f = frameH(found)
      if f and L and math.abs(f - L.floor) > 2 then
        L = probeLattice(scr, found)      -- font or scale changed: re-measure
        if L then found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = L.floor }, 0) end
      end
      if hideAppIfOurs(found:application(), found) then hideShield() end
      trace("parked; floor is %dpx", (L and L.floor) or -1)
    end)
    M.state = "hidden"
  elseif tries > 1200 and spawnTimer then
    -- 1200 * 0.05s = 60s: long enough for a first-run consent prompt to be
    -- answered before giving up on the window
    spawnTimer:stop()
    spawnTimer = nil
    spawnBefore = nil
    trace("drop terminal never appeared")
  end
end

function M.spawn()
  if spawnTimer then return end                        -- one spawn at a time
  if findWindow() then return end
  local last = hs.settings.get(SPAWN_KEY) or 0
  if os.time() - last < 15 then return end             -- do not spam-respawn
  -- chrome tone follows the system appearance; refresh it here so the cover
  -- can bow out on a light system instead of drawing a dark band
  local okstyle, style = pcall(function() return hs.host.interfaceStyle and hs.host.interfaceStyle() end)
  M.darkUI = okstyle and (tostring(style) == "Dark")
  local cmd = (M.cfg.command and M.cfg.command ~= "") and M.cfg.command or "true"
  local home = os.getenv("HOME") or "/"
  local workingDirectory = M.cfg.workingDirectory
  local function isDirectory(path)
    if type(path) ~= "string" or path == "" then return false end
    local ok, attrs = pcall(hs.fs.attributes, path)
    return ok and attrs and attrs.mode == "directory"
  end
  if not isDirectory(workingDirectory) then
    trace("working directory unavailable (%s); falling back to home", tostring(workingDirectory))
    workingDirectory = isDirectory(home) and home or "/"
  end
  -- Record which windows already exist: the newborn is adopted by id, which
  -- works even if the custom title never lands on it.
  spawnBefore = {}
  for _, w in ipairs(appWindows()) do
    local okid, id = pcall(function() return w:id() end)
    if okid and id then spawnBefore[id] = true end
  end
  if M.cfg.driver == "kitty" then
    -- Launch the clone's binary directly: no AppleScript, no Automation
    -- permission, no "wants to control Terminal" prompt.  The command goes to
    -- a LOGIN shell as ONE argv element, so the quoting inside it (the freeze
    -- wrapper) survives untouched -- there is no shell layer in between to
    -- mangle it.  --detach: the app survives this launcher.
    --
    -- THE SHELL TAIL.  Terminal.app's `do script` runs the command in an
    -- INTERACTIVE shell, so quitting the command (Ctrl+C in the TUI) always
    -- leaves you at a prompt in the same window.  `zsh -lic '<cmd>'` does not:
    -- the shell exits with the command, the window closes, the app quits --
    -- the panel vanishes where the user expected their terminal back
    -- (measured: exactly that, in an isolated clone).  So the command is
    -- followed by `exec /bin/zsh -li`: a real interactive login shell takes
    -- over the window, and quitting hermes drops you at a prompt where
    -- `hermes` can simply be run again (verified: Ctrl+C -> prompt, hermes ->
    -- fresh TUI, Ctrl+C -> prompt, window alive throughout).  shellOnExit
    -- = false turns the tail off, and then the window closes with the command
    -- -- Terminal's old `command` behaviour before `do script`.
    local bin = M.cfg.kittyBin
    if not (bin and hs.fs.attributes(bin)) then
      trace("kitty binary missing (%s); not spawning", tostring(bin))
      return
    end
    local cmd
    if not M.cfg.command or M.cfg.command == "" then
      cmd = "exec /bin/zsh -li"          -- a plain shell in the window
    else
      cmd = M.cfg.command
      if M.cfg.shellOnExit ~= false then
        cmd = cmd .. "; exec /bin/zsh -li"
      end
    end
    local args = { "--detach", "--directory", workingDirectory }
    for _, o in ipairs(M.cfg.kittyOpts or {}) do
      args[#args + 1] = "-o"
      args[#args + 1] = o
    end
    -- Keep Kitty sessions discoverable in the panel. The labels use Kitty's
    -- inherited terminal font; tab_bar_background=none makes the bar follow
    -- the terminal background. Show only the final working-directory name:
    -- full paths can fill the bar and leave no room for center alignment.
    -- The app-controlled title can include model names and long text.
    -- Preserve tab_bar_style from kitty.conf: a custom style loads the user's
    -- tab_bar.py and may draw extra header panels. Keep it top-aligned and
    -- visible even with a single tab; the labels remain HandyTerminal-specific.
    for _, o in ipairs({
      "tab_bar_edge=top",
      "tab_bar_align=center",
      "tab_bar_min_tabs=1",
      "tab_bar_background=none",
      "tab_title_template={index} /{tab.active_wd.rstrip('/').rsplit('/', 1)[-1]}",
      "tab_title_max_length=20",
      -- Ignore a user-defined active-only template (which may add the model).
      "active_tab_title_template=none",
      "active_tab_foreground=#edf3f6",
      "active_tab_font_style=normal",
      "inactive_tab_foreground=#82929e",
      "inactive_tab_font_style=normal",
    }) do
      args[#args + 1] = "-o"
      args[#args + 1] = o
    end
    -- Kitty handles focused-window shortcuts itself. The event tap below only
    -- forwards a shortcut when the visible panel is hovered but not focused.
    for i = 1, 9 do
      args[#args + 1] = "-o"
      args[#args + 1] = "map cmd+" .. i .. " goto_tab " .. i
    end
    -- Kitty defaults the resize redraw debounce to 0.5s on macOS, the same
    -- length as the panel glide. Append this after user options so the live
    -- TUI redraws at each resize instead of appearing only when motion ends.
    args[#args + 1] = "-o"
    args[#args + 1] = "resize_debounce_time=0.0 0.0"
    -- BORN AT THE DROP'S REAL SIZE.  Two measured facts about the hermes TUI
    -- drive this: (1) it reads the terminal grid once, near startup, and
    -- never re-lays-out for a LARGER grid afterwards (shrinks stick, growth
    -- is ignored -- so an app born one row tall keeps its one-row layout
    -- forever); (2) kitty's default remember_window_size=yes makes the clone
    -- open at the last REMEMBERED geometry, which is the parked sliver --
    -- so without these flags the app is born one row tall on every spawn.
    -- With remember_window_size=no plus the open geometry in pixels (kitty
    -- takes px here), the window exists at the exact open size before the
    -- command's first paint, and the park/show below never resize it again.
    local gm0 = geom(M.screen or M.screenHint or screenFor())
    -- kitty parses these values as integers: hs frames arrive as floats
    -- ("1920.0"), and kitty refuses the whole config -- the window lands on a
    -- "Errors parsing configuration" screen and your command never starts.
    local wpx = math.floor(gm0.w + 0.5)
    local hpx = math.floor(gm0.openH + 0.5)
    args[#args + 1] = "-o"
    args[#args + 1] = "remember_window_size=no"
    args[#args + 1] = "-o"
    args[#args + 1] = "initial_window_width=" .. wpx
    args[#args + 1] = "-o"
    args[#args + 1] = "initial_window_height=" .. hpx
    args[#args + 1] = "-T"
    args[#args + 1] = M.cfg.title
    args[#args + 1] = "/bin/zsh"
    args[#args + 1] = "-lic"
    args[#args + 1] = cmd
    trace("spawning drop kitty (%s)", bin)
    local t = hs.task.new(bin, function(code)
      trace("drop kitty launcher exited (%s)", tostring(code))
    end, args)
    pcall(function() t:start() end)
    keep[t] = true
    hs.settings.set(SPAWN_KEY, os.time())
    local tries = 0
    spawnTimer = hs.timer.doEvery(0.05, function()
      tries = tries + 1
      watchForNewWindow(tries)
    end)
    return
  end
  local cmd = (M.cfg.command and M.cfg.command ~= "") and M.cfg.command or "true"
  cmd = "cd '" .. workingDirectory:gsub("'", "'\\''") .. "' && " .. cmd
  -- AppleScript: open a Terminal window, run the command in its shell, and
  -- tag the window with a stable custom title so the module finds it again.
  -- The tab is switched to M.cfg.profile (if set) in the same pass, so the
  -- drop is frosted from its very first frame; try/end try means a profile
  -- that was never imported cannot stop the window from being created.
  local profileBlock = ""
  if M.cfg.profile and M.cfg.profile ~= "" then
    profileBlock = string.format(
      "try\nset current settings of t to settings set \"%s\"\nend try\n",
      asEscape(M.cfg.profile))
  end
  -- The script is written to a FILE and run from there, not handed around as
  -- `osascript -e` fragments: with -e every fragment travels through a shell
  -- that has to quote it, and the command legitimately contains single quotes
  -- (the config's freeze wrapper).  A plain .applescript file leaves no shell
  -- layer to mangle that quoting.
  local script = string.format(
    "tell application \"%s\"\n" ..
    "set t to do script \"%s\"\n" ..
    "set custom title of t to \"%s\"\n" ..
    "set title displays custom title of t to true\n" ..
    "%s" ..
    "end tell\n",
    M.cfg.app, asEscape(cmd), asEscape(M.cfg.title), profileBlock)
  trace("spawning drop terminal (%s)", M.cfg.app)
  local spath = (hs.fs.temporaryDirectory() or "/tmp") .. "/handy_terminal_spawn.applescript"
  local fh = io.open(spath, "w")
  if not fh then
    trace("cannot write %s; not spawning", spath)
    return
  end
  fh:write(script)
  fh:close()
  -- Run it backgrounded on purpose: the first time this runs, macOS may put up
  -- its one-time "wants to control Terminal" consent prompt, and a foreground
  -- osascript would block Hammerspoon's main thread until the user answers.
  local out = hs.execute(string.format("osascript '%s' >/dev/null 2>&1 &", spath)) or ""
  hs.settings.set(SPAWN_KEY, os.time())
  local tries = 0
  spawnTimer = hs.timer.doEvery(0.05, function()
    tries = tries + 1
    watchForNewWindow(tries)
  end)
  return out
end

function M.kill()
  if M.cfg.driver == "kitty" then
    -- Quitting the clone IS the reset: the drop's session goes with it, and
    -- your own kitty is a different app, so nothing of yours is involved.
    trace("quitting the drop kitty")
    if M.startTimer then
      pcall(function() M.startTimer:stop() end)
      keep[M.startTimer] = nil
      M.startTimer = nil
    end
    if M.timer then pcall(function() M.timer:stop() end) M.timer = nil end
    if M.fgz then thawNow("kill") end
    M.state, M.openH = "hidden", nil
    pcall(function() hs.settings.set(TTY_KEY, nil) end)
    local app = currentApp()
    if app then
      pcall(function() app:kill() end)
      after(1.0, function()
        local a = currentApp()
        if a then pcall(function() a:kill9() end) end
      end)
    end
    cache = nil
    M.collapsedActual = nil
    return
  end
  trace("closing drop terminal window")
  local function closeWindows()
    hs.execute(string.format(
      "osascript -e 'tell application \"%s\" to close (every window whose name contains \"%s\")'",
      M.cfg.app, asEscape(M.cfg.title)))
    cache = nil
    M.collapsedActual = nil
  end
  -- A Terminal window with a live process cannot be closed from AppleScript:
  -- the app puts up its "processes are still running" sheet and the close
  -- silently does nothing -- which is how a dead drop window survives a
  -- reset.  Hang up on everything on the tab's tty first (a HUP to a stopped
  -- process is only queued, so the CONT comes first), then close the now-empty
  -- window; the watchdog respawns the drop from scratch.
  local tty = hs.settings.get(TTY_KEY)
  if tty and tty ~= "" then
    pcall(function() hs.settings.set(TTY_KEY, nil) end)
    local t = hs.task.new(PS_BIN, function(code, out)
      for line in tostring(out or ""):gmatch("[^\n]+") do
        local p = line:match("^%s*(%d+)%s*$")
        if p then
          kill_async("-CONT", tonumber(p))
          kill_async("-HUP", tonumber(p))
        end
      end
      after(0.6, closeWindows)
    end, { "-t", tty:gsub("^/dev/", ""), "-o", "pid=" })
    pcall(function() t:start() end)
    keep[t] = true
    return
  end
  closeWindows()
end

-- -------------------------------------------------------------- the glide ---
-- Time-based panel geometry glide. Every write is INSTANT (duration 0),
-- snapped to the Terminal row lattice when present, skipped when unchanged,
-- and time-based so a loaded machine stretches the slide instead of jumping.
local smooth = function(t) return t * t * (3 - 2 * t) end

local function stopGlide()
  if M.startTimer then
    pcall(function() M.startTimer:stop() end)
    keep[M.startTimer] = nil
    M.startTimer = nil
  end
  if M.timer then pcall(function() M.timer:stop() end) M.timer = nil end
end

local function deferGlide(d, fn)
  local t
  t = after(d, function()
    if M.startTimer == t then M.startTimer = nil end
    fn()
  end)
  M.startTimer = t
  return t
end

local function glide(w, gm, h0, h1, dur, done, tag)
  h0, h1 = math.floor(h0 + 0.5), math.floor(h1 + 0.5)
  local lo, hi = math.min(h0, h1), math.max(h0, h1)
  local t0 = hs.timer.secondsSinceEpoch()
  local r, last, written = 0, t0, nil
  local st = { h0 = h0, h1 = h1, writes = 0, distinct = 0, seen = {},
               firstDelay = nil, maxGap = 0, prevT = t0, costMax = 0, costSum = 0, backward = 0 }
  local tm
  tm = hs.timer.new(M.cfg.stepInterval, function()
    local now = hs.timer.secondsSinceEpoch()
    local gap = now - st.prevT
    if gap > st.maxGap then st.maxGap = gap end
    st.prevT = now
    r = math.min(1, r + math.min(M.cfg.maxStep or 0.10, (now - last) / dur))
    last = now
    if now - t0 > dur * 2.0 then r = 1 end -- cannot deliver frames at all
    local h = math.floor(h0 + (h1 - h0) * smooth(r) + 0.5)
    h = snapH(gm.lat, h, lo, hi)
    if written == nil or h ~= written then
      local c0 = hs.timer.secondsSinceEpoch()
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = h }, 0)
      local cost = hs.timer.secondsSinceEpoch() - c0
      if cost > st.costMax then st.costMax = cost end
      st.costSum = st.costSum + cost
      if M.cfg.frameTrace then
        local f = w and w:frame() or { h = h, x = gm.x, y = gm.top }
        st[#st + 1] = string.format("%.3f value=%d h=%s x=%s y=%s",
          now - t0, h, f and tostring(f.h) or "?", f and tostring(f.x) or "?", f and tostring(f.y) or "?")
      end
      if written and ((h1 > h0 and h < written) or (h1 < h0 and h > written)) then
        st.backward = st.backward + 1
      end
      written = h
      st.writes = st.writes + 1
      if not st.seen[h] then st.seen[h] = true st.distinct = st.distinct + 1 end
      if not st.firstDelay then st.firstDelay = now - t0 end
    end
    if r >= 1 then
      tm:stop()
      M.timer = nil
      if written ~= h1 then -- land exactly, whatever the tick timing
        w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = h1 }, 0)
        st.writes = st.writes + 1
      end
      st.dur = now - t0
      local lat = M.gestureAt and (t0 - M.gestureAt) * 1000 or nil
      M.gstats = string.format("%s %d->%d in %.2fs: %d writes, %d distinct, first +%.0fms, maxgap %.0fms, cost avg/max %.1f/%.1fms, back %d%s",
        tag or "glide", h0, h1, st.dur, st.writes, st.distinct, (st.firstDelay or 0) * 1000,
        st.maxGap * 1000, (st.costSum / math.max(1, st.writes)) * 1000, st.costMax * 1000,
        st.backward, lat and string.format(", gesture->start %.0fms", lat) or "")
      hs.settings.set("handy_terminal_last_glide", M.gstats)
      M.lastFrameLog = st
      if done then done(st) end
    end
  end)
  tm:start()
  M.timer = tm
end

-- ------------------------------------------------------------------ states --
M.state = "hidden"          -- hidden | showing | shown | hiding
M.screen = nil              -- screen the drop lives on (remembered at show time)
M.prevWindow = nil          -- to restore focus after a retract
M.openH = nil               -- last known-good open height (hide fallback when
                            -- a live readback is unavailable)
-- Deferred callbacks may finish after a later scroll direction supersedes them.
local transitionId = 0
local function transitionIsCurrent(id, state)
  return transitionId == id and M.state == state
end

function M.show()
  if M.state == "shown" or M.state == "showing" then return end
  transitionId = transitionId + 1
  local thisTransition = transitionId
  local previousState = M.state
  local w = findWindow()
  if not w then
    M.state, M.openH = "hidden", nil
    if M.fgz then thawNow("panel missing before show") end
    M.spawn()
    return
  end
  stopGlide()
  -- remember where focus was, so we can hand it back on retract
  local focused = hs.window.focusedWindow()
  if focused and not isOurs(focused) then M.prevWindow = focused end
  M.state = "showing"
  local scr = (previousState == "hiding" or
               (M.cfg.driver == "kitty" and previousState == "showing"))
              and (M.screen or freshScreen()) or freshScreen()
  M.screen = scr
  if M.cfg.driver == "kitty" then
    local gm = geom(scr)
    local openH = math.floor(gm.openH + 0.5)
    local floor = math.max(1, math.floor((M.cfg.collapsedHeight or 24) + 0.5))
    gm.openH, gm.collapsedH = openH, floor
    gm.lat = { floor = floor, step = 1 } -- Kitty accepts exact pixel heights.
    M.openH = openH
    thawStale()
    -- An interrupted transition from a prior module version may have left the
    -- TUI stopped. Kitty must repaint through each grid resize, so release it
    -- before either starting or reversing a visible transition.
    if M.fgz then thawNow("kitty live resize") end
    thawSavedFreeze("kitty live resize")

    local function finishShow()
      if not transitionIsCurrent(thisTransition, "showing") then return end
      M.state = "shown"
      M.openH = openH
      thawNow("show done")
      pcall(function() if w:isVisible() then w:focus() end end)
    end

    if w:isVisible() then
      -- Reversing a close starts at the current visible height, while Kitty's
      -- live TUI redraws with each grid resize.
      local function beginSlide()
        if not transitionIsCurrent(thisTransition, "showing") then return end
        local startH = frameH(w) or floor
        startH = math.max(floor, math.min(openH, math.floor(startH + 0.5)))
        trace("show (kitty height, %d -> %d)", startH, openH)
        glide(w, gm, startH, openH, M.cfg.slide, finishShow, "kitty show")
      end
      beginSlide()
      return
    end

    -- A hidden Kitty window remains at full size between uses so its command
    -- can run normally. Let it settle at the target screen's open dimensions,
    -- then shrink and reveal it while its TUI handles the changing grid.
    w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = openH }, 0)
    deferGlide(math.max(0, M.cfg.prerender or 0), function()
      if not transitionIsCurrent(thisTransition, "showing") then return end
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floor }, 0)
      w:application():unhide()
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floor }, 0)
      w:raise()
      w:focus()
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floor }, 0)
      trace("show (kitty height, %d -> %d)", floor, openH)
      glide(w, gm, floor, openH, M.cfg.slide, finishShow, "kitty show")
    end)
    return
  end
  local gm = geom(scr)
  -- Floor comes from the VALIDATED lattice, never from a readback of the
  -- hidden window (those can be (0,0,0,0) and once poisoned the whole chain).
  local L = gm.lat
  local floorHere = (L and L.floor) or nil
  if not floorHere then
    L = probeLattice(scr, w)                 -- visible probe; re-hides itself
    floorHere = (L and L.floor) or math.max(1, M.cfg.collapsedHeight or 24)
  end
  gm.lat, gm.collapsedH = L, floorHere
  local openExact = gm.openH
  if L and L.step > 0 then
    -- land on the largest lattice value at or below the open height
    openExact = L.floor + math.floor((gm.openH - L.floor) / L.step) * L.step
  end
  thawStale()

  -- A direction change during Terminal's visible retract reverses from the
  -- live row height. Keep the current grid and frozen buffer instead of
  -- pre-rendering at full size and snapping back to the parked floor.
  if previousState == "hiding" and w:isVisible() then
    local startH = frameH(w) or floorHere
    startH = math.max(floorHere, math.min(openExact, math.floor(startH + 0.5)))
    if L and L.step > 0 then
      startH = floorHere + math.floor((startH - floorHere) / L.step) * L.step
    end
    M.openH = openExact
    w:raise()
    w:focus()
    syncShield(w, true)
    local frozen = M.fgz ~= nil or freezeNow()
    local function beginReverse()
      if not transitionIsCurrent(thisTransition, "showing") then return end
      trace("show (Terminal height, %d -> %d%s)", startH, openExact,
        frozen and " frozen" or "")
      glide(w, gm, startH, openExact, M.cfg.slide, function()
        if not transitionIsCurrent(thisTransition, "showing") then return end
        M.state = "shown"
        M.openH = openExact
        thawNow("show done")
        pcall(function() if w:isVisible() then w:focus() end end)
        syncShield(w, true)
      end, "show")
    end
    after(frozen and 0.02 or 0, beginReverse)
    return
  end

  local pre = (M.cfg.freezeSlide ~= false) and (M.cfg.prerender or 0.08) or 0
  if pre > 0 then
    -- Pre-render while still hidden: sharpen the window to its OPEN size so
    -- the app lays its UI out for the size it is about to have.  Its repaint
    -- here is invisible (the app is hidden); freezing BEFORE the reveal then
    -- keeps the layout static through the whole visible glide.
    w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = openExact }, 0)
  end
  after(pre, function()
    if not transitionIsCurrent(thisTransition, "showing") then return end
    local frozen = pre > 0 and freezeNow() or false
    after(frozen and 0.02 or 0, function()
      if not transitionIsCurrent(thisTransition, "showing") then return end
      -- 1) Park geometry + snap to the target screen in ONE instant write
      --    while the app is hidden: cross-screen moves are never part of the
      --    visible motion (that was the "diagonal slide between monitors").
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floorHere }, 0)
      -- 2) Reveal, then RE-ASSERT the floor frame while visible: hidden
      --    writes normally land, but this costs one instant write and rules
      --    out any stale/quantized geometry being on screen at the start of
      --    the glide.
      w:application():unhide()
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floorHere }, 0)
      w:raise()
      w:focus()
      -- measure the bar height here too: the value is only trustworthy while
      -- the window is visible, and a show is exactly that moment
      M.titlebarH = measureTitlebarH(w) or M.titlebarH
      syncShield(w, true) -- forced: focus() lands a beat after this line
      trace("show on %s: %d -> %d%s", tostring(scr:name()), floorHere, openExact,
        frozen and " frozen" or "")
      glide(w, gm, floorHere, openExact, M.cfg.slide, function()
        if not transitionIsCurrent(thisTransition, "showing") then return end
        M.state = "shown"
        M.openH = openExact
        -- the app re-lays-out once at the destination size (its pending
        -- SIGWINCHes coalesced into one); this repaint is a no-op because
        -- the buffer was pre-rendered at exactly this size
        thawNow("show done")
        pcall(function() if w:isVisible() then w:focus() end end)
        syncShield(w, true)
      end, "show")
    end)
  end)
end

function M.hide(restorePreviousFocus)
  if M.state == "hidden" or M.state == "hiding" then return end
  restorePreviousFocus = restorePreviousFocus ~= false
  transitionId = transitionId + 1
  local thisTransition = transitionId
  local w = findWindow()
  if not w then
    M.state, M.openH = "hidden", nil
    if M.fgz then thawNow("panel missing before hide") end
    return
  end
  stopGlide()
  if M.cfg.driver == "kitty" then
    if M.state == "showing" and not w:isVisible() then
      -- The user reversed the gesture during the hidden pre-render delay.
      -- Cancel before unhide; if the command was already stopped, release it.
      M.state, M.openH, M.prevWindow = "hidden", nil, nil
      if M.fgz then thawNow("show cancelled") end
      trace("cancel pending kitty show")
      return
    end
    if not w:isVisible() then
      M.state, M.openH = "hidden", nil
      if M.fgz then thawNow("already hidden") end
      return
    end
    local scr = M.screen or M.screenHint or screenFor()
    local gm = geom(scr)
    local floor = math.max(1, math.floor((M.cfg.collapsedHeight or 24) + 0.5))
    local openH = math.floor((M.openH or gm.openH) + 0.5)
    gm.openH, gm.collapsedH = openH, floor
    gm.lat = { floor = floor, step = 1 }
    M.state = "hiding"
    M.screen = scr
    thawStale()
    if M.fgz then thawNow("kitty live resize") end
    thawSavedFreeze("kitty live resize")
    local hcur = frameH(w) or openH
    local startH = math.max(floor, math.min(openH, math.floor(hcur + 0.5)))
    local function beginSlide()
      if not transitionIsCurrent(thisTransition, "hiding") then return end
      local liveH = frameH(w) or startH
      liveH = math.max(floor, math.min(openH, math.floor(liveH + 0.5)))
      trace("hide (kitty height, %d -> %d)", liveH, floor)
      glide(w, gm, liveH, floor, M.cfg.slide, function()
        if not transitionIsCurrent(thisTransition, "hiding") then return end
        local app = w:application()
        local parked = hideAppIfOurs(app, w)
        if parked then hideShield() else syncShield(w) end
        local function finishPark(attempt)
          if not transitionIsCurrent(thisTransition, "hiding") then return end
          local appHidden = false
          pcall(function() appHidden = app and app:isHidden() end)
          if parked and appHidden then
            -- Kitty's TUI must resume at its open grid size, not the collapsed
            -- row count. Wait until the app is hidden before restoring it.
            w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = openH }, 0)
          elseif parked and attempt < 5 then
            hideAppIfOurs(app, w)
            deferGlide(0.05, function() finishPark(attempt + 1) end)
            return
          end
          thawNow("hide done")
          M.state = "hidden"
          M.openH = nil
          local pw = M.prevWindow
          M.prevWindow = nil
          if restorePreviousFocus and pw then
            pcall(function()
              if pw:isVisible() then pw:focus() else pw:application():activate() end
            end)
          end
        end
        deferGlide(0.05, function() finishPark(1) end)
      end, "kitty hide")
    end
    beginSlide()
    return
  end
  -- always use the screen we were shown on: once the window is parked the app
  -- is hidden and w:screen() can report a different display
  local scr = M.screen or M.screenHint or screenFor()
  local gm = geom(scr)
  local L = gm.lat
  if not L then L = probeLattice(scr, w) gm.lat = L end
  local floor = (L and L.floor) or math.max(1, M.cfg.collapsedHeight or 24)
  M.state = "hiding"
  -- start height: a validated live readback, but NEVER lower than the last
  -- known-good open height -- a stale-but-plausible readback of the PARKED
  -- height while the panel was really open made the retract glide 160->160
  -- (one no-op write) and then vanish: the user-visible "teleport".  Taking
  -- the max is safe: a wrong-and-larger h0 only writes the larger value on
  -- the first frame (16ms) before descending smoothly.
  local hcur = frameH(w)
  local h0 = math.max(hcur or 0, M.openH or 0, floor)
  thawStale()
  -- Freeze the app for the visible descent: the buffer holds the open-size
  -- layout, the window shrinks over a static picture, and the app is not
  -- resumed until AFTER it is hidden again -- so its re-layout repaint for
  -- the small size is never seen.
  local frozen = freezeNow()
  trace("hide on %s: %d -> %d%s", tostring(scr:name()), h0, floor,
    frozen and " frozen" or "")
  after(frozen and 0.02 or 0, function()
    if not transitionIsCurrent(thisTransition, "hiding") then return end
    glide(w, gm, h0, floor, M.cfg.slide, function()
      if not transitionIsCurrent(thisTransition, "hiding") then return end
      M.state = "hidden"
      M.openH = nil
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floor }, 0)
      -- settle, then validate the parked height WHILE still visible
      -- (readbacks are only trustworthy while the app is up); re-measure if
      -- it drifted, and only then hide the app
      after(0.10, function()
        if not transitionIsCurrent(thisTransition, "hidden") then return end
        local f = frameH(w)
        local L2 = M.lattice[tostring(scr:id())]
        if f and L2 and math.abs(f - L2.floor) > 3 then
          L2 = probeLattice(scr, w)
          if L2 then w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = L2.floor }, 0) end
        end
        -- the shield is a canvas of ours, not part of the app: hiding the app
        -- does not hide it, so it leaves with the drop.  If a foreign window
        -- keeps the app visible (parked sliver), the cover has to stay.
        if hideAppIfOurs(w:application(), w) then hideShield() else syncShield(w) end
        thawNow("hide done")
      end)
      local pw = M.prevWindow
      M.prevWindow = nil
      if restorePreviousFocus and pw then
        pcall(function()
          if pw:isVisible() then pw:focus() else pw:application():activate() end
        end)
      end
    end, "hide")
  end)
end

function M.toggle()
  if M.state == "shown" or M.state == "showing" then M.hide() else M.show() end
end

-- ------------------------------------------------------- keep the OS honest --
local function watchdog()
  -- Resolve the target screen here (every 5s) rather than in show(): it is an
  -- accessibility query, and running it while the user waits for the slide
  -- adds a visible delay before the first frame.
  M.screenHint = screenFor()
  M.hintAt = hs.timer.secondsSinceEpoch()
  -- release an over-age freeze first: a stuck STOP must never outlive the
  -- glide that placed it, however the module got interrupted
  if M.fgz then thawStale() end
  if M.state ~= "hidden" then return end
  local w = findWindow()
  if not w then
    -- the window is gone (closed, or the app quit): bring it back, but never
    -- spam-respawn if the launch is failing (M.spawn has its own 15s guard)
    M.spawn()
    return
  end
  if M.cfg.driver == "kitty" then
    -- Keep Kitty's live grid at its full open size between gestures. The
    -- visible transition alone uses the collapsed height.
    local parked = hideAppIfOurs(w:application(), w)
    if parked then
      hideShield()
      local scr = M.screenHint or screenFor()
      local gm = geom(scr)
      local openH = math.floor(gm.openH + 0.5)
      w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = openH }, 0)
    else
      syncShield(w)
    end
    resolveFg()
    return
  end
  if hideAppIfOurs(w:application(), w) then hideShield() else syncShield(w) end
  local scr = M.screen or M.screenHint
  local gm = geom(scr)
  local L = gm.lat
  local floor = (L and L.floor) or nil
  if not floor then
    -- no validated lattice for this screen yet: probe while visible (rare)
    L = probeLattice(scr, w)
    floor = (L and L.floor) or nil
  end
  if not floor then return end
  local want = { x = gm.x, y = gm.top, w = gm.w, h = floor }
  local f = w:frame()
  local h = (f and type(f.h) == "number" and f.h) or nil
  local bad = (not f) or (not h) or h < minPlausibleH()
  if bad or math.abs(f.y - want.y) > 2 or math.abs(h - want.h) > 2 or math.abs(f.x - want.x) > 2 then
    w:setFrame(want, 0)
  end
  -- keep the foreground pid cache warm off the gesture path
  resolveFg()
end

-- ------------------------------------------------------------------ input ---
local D = hs.eventtap.event.types
local held, used, heldFlags = false, false, {}
local scrollAccum, scrollSign, lastAction = 0, 0, nil
local actionSequence, queuedAction = 0, nil

local function sameWindow(a, b)
  if not a or not b then return false end
  local oka, aid = pcall(function() return a:id() end)
  local okb, bid = pcall(function() return b:id() end)
  return oka and okb and aid ~= nil and aid == bid
end

local function panelHasFocus()
  local panel = findWindow()
  local focused = hs.window.focusedWindow()
  return sameWindow(panel, focused)
end

local kittyTabKeys = {}
for i = 1, 9 do
  local code = hs.keycodes.map[tostring(i)]
  if code then kittyTabKeys[code] = i end
end
local capturedTabKeys = {}

local function panelUnderPointer(panel)
  -- Hit-test the topmost AX window, not just the panel frame: another app can
  -- cover an open panel when autoHideOnBlur is disabled. Fail open if AX is
  -- unavailable so Cmd+digits keep working in the focused app.
  local ok, hovered = pcall(function()
    local element = hs.axuielement.systemElementAtPosition(hs.mouse.absolutePosition())
    if not element then return nil end
    local window = element:attributeValue("AXRole") == "AXWindow" and element
                   or element:attributeValue("AXWindow")
    return window and window:asHSWindow()
  end)
  return ok and sameWindow(hovered, panel)
end

local function hoveredKittyPanel()
  local ok, panel = pcall(function()
    local w = findWindow()
    if w and w:isVisible() and not sameWindow(w, hs.window.focusedWindow())
      and panelUnderPointer(w) then return w end
  end)
  return ok and panel or nil
end

local function focusHoveredTab(panel, code)
  after(0, function()
    if M.cfg.driver ~= "kitty" or M.state ~= "shown"
      or not sameWindow(findWindow(), panel) then return end
    if not pcall(function() panel:focus() end) then return end
    after(0.05, function()
      if M.cfg.driver ~= "kitty" or M.state ~= "shown"
        or not sameWindow(findWindow(), panel)
        or not sameWindow(hs.window.focusedWindow(), panel) then return end
      local app = panel:application()
      if not app then return end
      for _, down in ipairs({ true, false }) do
        local key = hs.eventtap.event.newKeyEvent({ "cmd" }, code, down)
        key:setProperty(hs.eventtap.event.properties.eventSourceUserData, MQ)
        key:post(app)
      end
    end)
  end)
end

local function cancelQueuedScrollAction()
  actionSequence = actionSequence + 1
  queuedAction = nil
  lastAction = nil
end

local function scheduleAutoHide()
  -- Focus changes can arrive just before macOS updates focusedWindow(). Check
  -- twice so a delayed focus handoff cannot leave the panel parked in front.
  for _, delay in ipairs({ 0.05, 0.20 }) do
    after(delay, function()
      if M.state ~= "shown" and M.state ~= "showing" then return end
      if not panelHasFocus() then
        cancelQueuedScrollAction()
        M.hide(false) -- keep the app the user chose in front
      end
    end)
  end
end

local function queueScrollAction(action)
  local targetActive = (action == "show" and
    (M.state == "showing" or M.state == "shown")) or
    (action == "hide" and (M.state == "hiding" or M.state == "hidden"))
  if action == lastAction and (targetActive or queuedAction == action) then return end

  actionSequence = actionSequence + 1
  local thisAction = actionSequence
  lastAction, queuedAction = action, action
  after(0, function()
    if actionSequence ~= thisAction then return end
    queuedAction = nil
    if action == "show" then M.show() else M.hide() end
    -- A missing panel leaves M.show() in the hidden state while it spawns.
    -- Permit another same-direction tick in this hold to retry after adoption.
    if action == "show" and M.state == "hidden" and lastAction == action then
      lastAction = nil
    end
  end)
end

local function postBacktick()
  local ev = hs.eventtap.event.newKeyEvent(heldFlags, M.cfg.keycode, true)
  ev:setProperty(hs.eventtap.event.properties.eventSourceUserData, MQ)
  ev:post()
  local up = hs.eventtap.event.newKeyEvent(heldFlags, M.cfg.keycode, false)
  up:setProperty(hs.eventtap.event.properties.eventSourceUserData, MQ)
  up:post()
end

local function isOurs2(e)
  local v = e:getProperty(hs.eventtap.event.properties.eventSourceUserData)
  return v == MQ
end

local tap = hs.eventtap.new({ D.keyDown, D.keyUp, D.scrollWheel, D.tapDisabledByTimeout }, function(e)
  local t = e:getType()
  if t == D.tapDisabledByTimeout then
    capturedTabKeys = {} -- key-up may have been lost while the tap was down
    tap:start()
    return false
  end
  if t == D.keyDown or t == D.keyUp then
    local code = e:getKeyCode()
    if code ~= M.cfg.keycode and not kittyTabKeys[code] then return false end
    if isOurs2(e) then return false end
    if M.cfg.driver == "kitty" and kittyTabKeys[code] then
      if t == D.keyUp and capturedTabKeys[code] then
        capturedTabKeys[code] = nil
        return true
      end
      if t == D.keyDown then
        if capturedTabKeys[code] then return true end -- swallow repeats
        local flags = e:getFlags()
        if flags.cmd and not (flags.shift or flags.alt or flags.ctrl or flags.fn)
          and M.state == "shown" then
          local panel = hoveredKittyPanel()
          if panel then
            capturedTabKeys[code] = true
            focusHoveredTab(panel, code) -- never focus/post inside the tap
            return true
          end
        end
      end
    end
    if code ~= M.cfg.keycode then return false end
    local flags = e:getFlags()
    if flags.cmd or flags.ctrl or flags.alt or flags.fn then return false end
    if t == D.keyDown then
      if e:getProperty(hs.eventtap.event.properties.keyboardEventAutorepeat) == 1 then
        return true -- swallow repeats while held
      end
      held, used, scrollAccum, scrollSign, lastAction = true, false, 0, 0, nil
      heldFlags = { shift = flags.shift or nil }
      -- The user is about to gesture: refresh the target screen now, outside
      -- the tap callback.  Only needed when following the focused window.
      if M.cfg.screen == "focused" then
        after(0, function()
          M.screenHint = screenFor()
          M.hintAt = hs.timer.secondsSinceEpoch()
        end)
      end
      return true
    else
      if not held then return true end
      held = false
      scrollAccum = 0
      scrollSign, lastAction = 0, nil
      if not used then postBacktick() end
      return true
    end
  end
  if t == D.scrollWheel then
    if not held then return false end
    used = true
    local idx = hs.eventtap.event.properties
    local pd = e:getProperty(idx.scrollWheelEventPointDeltaAxis1) or 0
    local ld = e:getProperty(idx.scrollWheelEventDeltaAxis1) or 0
    local d = (pd ~= 0) and pd or ld
    -- Ignore inertial events after fingers leave the trackpad, but accept a
    -- fresh scroll phase so an intentional opposite-direction gesture can
    -- reverse the panel before the previous inertia has fully settled.
    local momentum = e:getProperty(idx.scrollWheelEventMomentumPhase) or 0
    local phase = e:getProperty(idx.scrollWheelEventScrollPhase) or 0
    if momentum ~= 0 and phase == 0 then return true end
    if d == 0 then return true end
    local sign = d < 0 and -1 or 1
    if sign ~= scrollSign then scrollAccum = d else scrollAccum = scrollAccum + d end
    scrollSign = sign
    if math.abs(scrollAccum) < M.cfg.scrollThreshold then return true end
    local now = hs.timer.secondsSinceEpoch()
    local down = (scrollAccum < 0)  -- negative = content scrolls down (natural on trackpads)
    if M.cfg.flip then down = not down end
    local action = down and "show" or "hide"
    M.lastScroll = { pd = pd, ld = ld, accumulated = scrollAccum, down = down, action = action }
    M.gestureAt = now
    -- Run the work outside the tap callback.  The callback must return fast,
    -- and the glide's frames are serviced by the main run loop - which cannot
    -- run while we are still inside a tap callback with a stream of scroll
    -- events queued up behind us.
    queueScrollAction(action)
    return true -- swallow the scroll so the app underneath does not move
  end
  return false
end)
tap:start()

-- re-arm the tap if the system disables it
every(5, function()
  if not tap:isEnabled() then
    capturedTabKeys = {}
    tap:start()
  end
end)
M.tap = tap

-- --------------------------------------------------------------- niceties ---
if M.cfg.autoHideOnBlur then
  local wf = hs.window.filter.new(false):setAppFilter(M.cfg.app, {})
  wf:subscribe(hs.window.filter.windowUnfocused, function(win)
    if win then scheduleAutoHide() end
  end)
  M.wf = wf -- retained: an unreferenced filter stops delivering events
end

-- the chrome shield follows focus: on while the drop's own window is focused,
-- off the moment anything else is (see the v4.5 architecture note -- an
-- always-on strip would float over whatever window is at the top of the
-- screen the moment the user clicks away from an open panel)
do
  local wfs = hs.window.filter.new(false):setAppFilter(M.cfg.app, {})
  wfs:subscribe({ hs.window.filter.windowFocused, hs.window.filter.windowUnfocused },
    function() syncSoon() end)
  M.wfShield = wfs -- retained, same reason
  -- and once per app activation: a windowFocused/Unfocused pair does not
  -- always fire (activating an app with no windows changes no window's focus)
  local aw = hs.application.watcher.new(function(appName, event)
    if event == hs.application.watcher.activated then
      syncSoon()
    elseif event == hs.application.watcher.deactivated then
      syncSoon()
      if M.cfg.autoHideOnBlur and appName == M.cfg.app then scheduleAutoHide() end
    end
  end)
  aw:start()
  M.awShield = aw
end

M.hotkey = hs.hotkey.bind({ "cmd", "alt" }, "`", function() M.toggle() end)
hs.autoLaunch(true)
every(5, watchdog)

-- first run: make sure the terminal exists and is parked (invisible)
after(1.0, function()
  if not findWindow() then M.spawn() end
end)

-- release any freeze a previous reload (or a crash) left behind, then cache
-- the drop's tty + foreground pid while things are idle
after(1.5, function()
  thawSavedFreeze("module load")
  resolveFg()
end)

-- the Terminal profile is what gives the drop its frosted look; a missing
-- profile is not an error (the window keeps Terminal's default), but it earns
-- one trace line so the reason is obvious
after(2.0, function()
  local prof = M.cfg.profile
  if not (prof and prof ~= "") then return end
  local esc = function(s) return (tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"')) end
  local script = string.format(
    "osascript -e 'tell application \"%s\" to return (count of (settings sets whose name = \"%s\"))'",
    esc(M.cfg.app), esc(prof))
  local t = hs.task.new("/bin/sh", function(code, out)
    if tostring(out or ""):match("^%s*0%s*$") then
      trace("Terminal profile \"%s\" is not installed; the drop keeps the default look", prof)
    end
  end, { "-c", script })
  pcall(function() t:start() end)
  keep[t] = true
end)

-- ------------------------------------------------------------------ debug ---
function M.debug()
  local w = findWindow()
  local h = frameH(w)
  local scr = M.screen or M.screenHint
  local L = scr and M.lattice[tostring(scr:id())]
  return string.format(
    "driver=%s state=%s visible=%s app=%s profile=%s screen=%s lattice=%s collapsed=%s h=%s shield=%s bar=%s wpressed=%s used=%s tap=%s fg=%s safe=%s frozen=%s",
    M.cfg.driver or "?",
    M.state,
    tostring(w and w:isVisible()),
    M.cfg.app,
    M.cfg.profile or "-",
    scr and (tostring(scr:id()) .. "/" .. tostring(scr:name())) or "-",
    L and string.format("floor=%d step=%d", L.floor, L.step) or "-",
    tostring(M.collapsedActual),
    h and string.format("%d", h) or "unreadable",
    (shield and (shield:isShowing() and "shown" or "off")) or "-",
    string.format("%s/%s", tostring(M.titlebarH), tostring(M.darkUI)),
    tostring(held), tostring(used), tostring(tap:isEnabled()),
    fgCache and tostring(fgCache.pid) or "-",
    fgCache and tostring(fgCache.safe) or "-",
    M.fgz and tostring(M.fgz.pid) or "-")
end

-- Hold ` once, scroll down and then up, using synthetic events.
-- NOTE: the key events must NOT be tagged with MQ -- the tap skips tagged
-- events (that is how it ignores its own re-posted backtick), so a tagged
-- press would never register as a hold.
function M.selftest()
  local res = {}
  local function tapKey(isDown)
    local e = hs.eventtap.event.newKeyEvent({}, M.cfg.keycode, isDown)
    e:post()
  end
  res[#res + 1] = "start: " .. M.debug()
  M.hide()
  after(0.9, function()
    tapKey(true)
    after(0.05, function() hs.eventtap.event.newScrollEvent({ 0, -10 }, {}):post() end)
    after(0.85, function() hs.eventtap.event.newScrollEvent({ 0, 10 }, {}):post() end)
    after(1.05, function() tapKey(false) end)
  end)
  after(2.2, function()
    res[#res + 1] = "after same-hold down/up: " .. M.debug()
    M.selftestResult = res
    hs.printf("%s", "[handy_terminal] selftest: " .. table.concat(res, " | "))
  end)
  return res
end

-- ------------------------------------------------------------- measurement --
-- M.measure(n) runs n open/close cycles with per-frame logging enabled and
-- leaves a readable summary in M.measureResult.  Trigger it, then fetch:
--     hs -c 'print(require("handy_terminal").measureResult)'
function M.measure(cycles, waitShow, waitHide)
  cycles = cycles or 3
  waitShow = waitShow or 1.2
  waitHide = waitHide or 1.4
  local old = M.cfg.frameTrace
  M.cfg.frameTrace = true
  local runs = {}
  local i = 0
  local function next1()
    i = i + 1
    if i > cycles then
      M.cfg.frameTrace = old
      M.measureResult = table.concat(runs, "\n")
      hs.settings.set("handy_terminal_measure", M.measureResult)
      return
    end
    M.gestureAt = hs.timer.secondsSinceEpoch()
    M.show()
    after(M.cfg.slide + waitShow, function()
      runs[#runs + 1] = "SHOW  " .. (M.gstats or "?")
      M.gestureAt = hs.timer.secondsSinceEpoch()
      M.hide()
      after(M.cfg.slide + waitHide, function()
        runs[#runs + 1] = "HIDE  " .. (M.gstats or "?")
        next1()
      end)
    end)
  end
  next1()
  return "measuring " .. cycles .. " cycles"
end

-- M.loadTest("cpu", true) starts 4 spinning CPUs to simulate a loaded machine;
-- M.loadTest(nil, false) stops them.  No shell backgrounding tricks needed.
function M.loadTest(kind, on)
  M._load = M._load or {}
  if not on then
    for _, t in ipairs(M._load) do pcall(function() t:terminate() end) end
    M._load = {}
    return "load off"
  end
  if kind == "cpu" or kind == nil then
    for _ = 1, 4 do
      local t = hs.task.new("/bin/sh", function() end, { "-c", "yes > /dev/null" })
      t:start()
      M._load[#M._load + 1] = t
    end
    return "cpu load on (4x yes)"
  end
  return "unknown load " .. tostring(kind)
end

return M
