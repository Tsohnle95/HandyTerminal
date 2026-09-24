-- handy_terminal.lua -- a drop-down terminal for macOS, for Hammerspoon.
--
--   hold ` + scroll down    -> the terminal slides down from the top edge
--   hold ` + scroll up      -> it slides back up out of view
--   tap ` alone             -> types a normal backtick
--   cmd+alt+`               -> same as the scroll gesture (fallback toggle)
--
-- The panel is a real Terminal.app window running M.cfg.command in the
-- window's own shell.  It survives being parked: pull it down, use it, send it
-- back up, and the session is waiting exactly as you left it.
--
-- ---------------------------------------------------------------------------
-- ARCHITECTURE (v4 -- rebuilt for smoothness; read this before editing)
--
-- * Motion is a HEIGHT reveal with the top edge pinned below the menu bar.
--   macOS never displays a visible window above the usable-area top, so a
--   translation slide is impossible; the window grows/shrinks instead.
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
--   while the app is still hidden (invisible), and the visible glide only
--   ever changes the height.  No diagonal travel, ever.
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
-- * ONE HOLD = ONE GESTURE: once a scroll has triggered a show/hide, the rest
--   of that hold (including trackpad momentum, which can keep emitting ticks
--   for over a second) is swallowed.  Without the latch, a late momentum tick
--   re-triggers the opposite action and the slide reverses mid-flight.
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
  -- The app the drop lives in and what to run inside it.  "" gives a plain
  -- interactive shell.  The command runs in the window's own shell (Terminal
  -- opens your login shell), so the PATH from ~/.zshrc applies, and when the
  -- command exits you are left at a shell prompt in the same window.
  app     = "Terminal",
  command = "hermes",

  -- window
  title        = "HandyTerminal",
  heightFraction = 0.45,  -- open height as a fraction of the usable screen height
  minHeight    = 280,     -- px, floor for the open height
  maxHeight    = 560,     -- px, ceiling for the open height (0 = no ceiling)
  collapsedHeight = 24,   -- px, first-run guess; the real floor is measured

  -- motion
  slide        = 0.50,    -- seconds for the slide in / out
  stepInterval = 0.016,   -- glide tick (16ms = 60fps).  Writes are skipped
                          -- when the lattice value has not changed, so the
                          -- real write cadence is about one per row step.
  maxStep      = 0.08,    -- never advance more than this fraction of the slide
                          -- in one frame: a loaded machine slows the slide
                          -- instead of collapsing it into a jump.
  autoHideOnBlur = false, -- slide away when you click into another app

  -- input
  keycode      = 50,      -- ` / ~ on a US layout
  scrollThreshold = 1,    -- minimum scroll delta to count as a gesture
  cooldown     = 0.30,    -- seconds; ignore further scrolls during a hold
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
local MIN_PLAUSIBLE_H = 80

-- validated readback: the window's height, or nil when untrustworthy
local function frameH(w)
  if not w then return nil end
  local ok, f = pcall(function() return w:frame() end)
  if not ok or not f or type(f.h) ~= "number" then return nil end
  if f.h < MIN_PLAUSIBLE_H then return nil end
  return f.h
end

function isOurs(w)
  if not w then return false end
  local a = w:application()
  if not a or a:name() ~= M.cfg.app then return false end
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
  local ok, saved = pcall(function() return hs.settings.get(LATTICE_KEY) end)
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
    return prev
  end
  local L = { floor = math.floor(floor), step = step, base = math.floor(base or floor), at = os.time() }
  M.lattice[key] = L
  saveLattice()
  req(L.floor)
  if rehide then local a = currentApp() if a then pcall(function() a:hide() end) end end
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

local function asEscape(s)
  return (s:gsub("\\", "\\\\"):gsub('"', '\\"'))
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
    local gm = geom(M.screen or M.screenHint or screenFor())
    -- Give the window its full size FIRST, while everything is still in plain
    -- sight (the command starts in a full-height grid; spawned one row tall,
    -- its startup output scrolls away and the reveal shows nothing), measure
    -- the row lattice while the app is still visible (hidden reads lie), and
    -- only then hide the app -- the window and all of this become invisible
    -- from here on, and a pull-down during the settle still works.
    found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = gm.openH }, 0)
    local scr = M.screen or M.screenHint or screenFor()
    if not latticeFor(scr) then probeLattice(scr, found) end
    hideAppIfOurs(found:application(), found)
    trace("drop terminal is up; settling before parking")
    after(2.0, function()
      if M.state == "hidden" then
        found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = gm.openH }, 0)
      end
    end)
    -- Park only after the command has settled: a TUI cold start takes a few
    -- seconds and it should finish that at full size, not mid-shrink.  The
    -- lattice is already measured; park to its floor and re-check the floor
    -- against a fresh (visible) measurement if it does not land.
    after(6.0, function()
      if M.state ~= "hidden" then return end
      local L = latticeFor(scr)
      if not L then L = probeLattice(scr, found) end
      local floor = (L and L.floor) or gm.collapsedH
      found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floor }, 0)
      local f = frameH(found)
      if f and L and math.abs(f - L.floor) > 2 then
        L = probeLattice(scr, found)      -- font or scale changed: re-measure
        if L then found:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = L.floor }, 0) end
      end
      hideAppIfOurs(found:application(), found)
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
  local cmd = (M.cfg.command and M.cfg.command ~= "") and M.cfg.command or "true"
  -- Record which windows already exist: the newborn is adopted by id, which
  -- works even if the custom title never lands on it.
  spawnBefore = {}
  for _, w in ipairs(appWindows()) do
    local okid, id = pcall(function() return w:id() end)
    if okid and id then spawnBefore[id] = true end
  end
  -- AppleScript: open a Terminal window, run the command in its shell, and
  -- tag the window with a stable custom title so the module finds it again.
  local script = string.format(
    "osascript -e 'tell application \"%s\"' " ..
    "-e 'set t to do script \"%s\"' " ..
    "-e 'set custom title of t to \"%s\"' " ..
    "-e 'set title displays custom title of t to true' " ..
    "-e 'end tell'",
    M.cfg.app, asEscape(cmd), asEscape(M.cfg.title))
  trace("spawning drop terminal (%s)", M.cfg.app)
  -- Run it backgrounded on purpose: the first time this runs, macOS may put up
  -- its one-time "wants to control Terminal" consent prompt, and a foreground
  -- osascript would block Hammerspoon's main thread until the user answers.
  local out = hs.execute(script .. " >/dev/null 2>&1 &") or ""
  hs.settings.set(SPAWN_KEY, os.time())
  local tries = 0
  spawnTimer = hs.timer.doEvery(0.05, function()
    tries = tries + 1
    watchForNewWindow(tries)
  end)
  return out
end

function M.kill()
  trace("closing drop terminal window")
  hs.execute(string.format(
    "osascript -e 'tell application \"%s\" to close (every window whose name contains \"%s\")'",
    M.cfg.app, asEscape(M.cfg.title)))
  cache = nil
  M.collapsedActual = nil
end

-- -------------------------------------------------------------- the glide ---
-- Height animation with the top edge pinned.  Every write is INSTANT
-- (duration 0), snapped to the measured row lattice, skipped when unchanged,
-- and time-based so a loaded machine stretches the slide instead of jumping.
local smooth = function(t) return t * t * (3 - 2 * t) end

local function stopGlide()
  if M.timer then pcall(function() M.timer:stop() end) M.timer = nil end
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
        local f = w:frame()
        st[#st + 1] = string.format("%.3f w=%d r=%s x=%s y=%s",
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
M.fired = false             -- one hold = one gesture (set on the first scroll)

function M.show()
  if M.state == "shown" or M.state == "showing" then return end
  local w = findWindow()
  if not w then
    M.spawn()
    return
  end
  stopGlide()
  -- remember where focus was, so we can hand it back on retract
  local focused = hs.window.focusedWindow()
  if focused and not isOurs(focused) then M.prevWindow = focused end
  M.state = "showing"
  local scr = freshScreen()
  M.screen = scr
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
  -- 1) Park geometry + snap to the target screen in ONE instant write while
  --    the app is hidden: cross-screen moves are never part of the visible
  --    motion (that was the "diagonal slide between monitors").
  w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floorHere }, 0)
  -- 2) Reveal, then RE-ASSERT the floor frame while visible: hidden writes
  --    normally land, but this costs one instant write and rules out any
  --    stale/quantized geometry being on screen at the start of the glide.
  w:application():unhide()
  w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floorHere }, 0)
  w:raise()
  w:focus()
  local openExact = gm.openH
  if L and L.step > 0 then
    -- land on the largest lattice value at or below the open height
    openExact = L.floor + math.floor((gm.openH - L.floor) / L.step) * L.step
  end
  trace("show on %s: %d -> %d", tostring(scr:name()), floorHere, openExact)
  glide(w, gm, floorHere, openExact, M.cfg.slide, function()
    M.state = "shown"
    M.openH = openExact
    pcall(function() if w:isVisible() then w:focus() end end)
  end, "show")
end

function M.hide()
  if M.state == "hidden" or M.state == "hiding" then return end
  local w = findWindow()
  if not w then M.state = "hidden" return end
  stopGlide()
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
  trace("hide on %s: %d -> %d", tostring(scr:name()), h0, floor)
  glide(w, gm, h0, floor, M.cfg.slide, function()
    M.state = "hidden"
    M.openH = nil
    w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = floor }, 0)
    -- settle, then validate the parked height WHILE still visible (readbacks
    -- are only trustworthy while the app is up); re-measure if it drifted,
    -- and only then hide the app
    after(0.10, function()
      local f = frameH(w)
      local L2 = M.lattice[tostring(scr:id())]
      if f and L2 and math.abs(f - L2.floor) > 3 then
        L2 = probeLattice(scr, w)
        if L2 then w:setFrame({ x = gm.x, y = gm.top, w = gm.w, h = L2.floor }, 0) end
      end
      hideAppIfOurs(w:application(), w)
    end)
    local pw = M.prevWindow
    M.prevWindow = nil
    if pw then
      pcall(function()
        if pw:isVisible() then pw:focus() else pw:application():activate() end
      end)
    end
  end, "hide")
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
  if M.state ~= "hidden" then return end
  local w = findWindow()
  if not w then
    -- the window is gone (closed, or the app quit): bring it back, but never
    -- spam-respawn if the launch is failing (M.spawn has its own 15s guard)
    M.spawn()
    return
  end
  hideAppIfOurs(w:application(), w)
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
  local bad = (not f) or (not h) or h < MIN_PLAUSIBLE_H
  if bad or math.abs(f.y - want.y) > 2 or math.abs(h - want.h) > 2 or math.abs(f.x - want.x) > 2 then
    w:setFrame(want, 0)
  end
end

-- ------------------------------------------------------------------ input ---
local D = hs.eventtap.event.types
local held, used, heldFlags, lastAction = false, false, {}, 0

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
    tap:start()
    return false
  end
  if t == D.keyDown or t == D.keyUp then
    if e:getKeyCode() ~= M.cfg.keycode then return false end
    if isOurs2(e) then return false end
    local flags = e:getFlags()
    if flags.cmd or flags.ctrl or flags.alt or flags.fn then return false end
    if t == D.keyDown then
      if e:getProperty(hs.eventtap.event.properties.keyboardEventAutorepeat) == 1 then
        return true -- swallow repeats while held
      end
      held, used, M.fired = true, false, false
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
      M.fired = false
      if not used then postBacktick() end
      return true
    end
  end
  if t == D.scrollWheel then
    if not held then return false end
    used = true
    -- one hold = one gesture: after the first trigger, swallow the rest of
    -- the hold (trackpad momentum keeps emitting ticks for up to ~2s, and a
    -- late tick used to re-trigger the OPPOSITE action and reverse the slide
    -- in mid-air)
    if M.fired then return true end
    local now = hs.timer.secondsSinceEpoch()
    if now - lastAction < M.cfg.cooldown then return true end
    local idx = hs.eventtap.event.properties
    local pd = e:getProperty(idx.scrollWheelEventPointDeltaAxis1) or 0
    local ld = e:getProperty(idx.scrollWheelEventDeltaAxis1) or 0
    local d = (pd ~= 0) and pd or ld
    if math.abs(d) < M.cfg.scrollThreshold then return true end
    local down = (d < 0)  -- negative = content scrolls down (natural on trackpads)
    if M.cfg.flip then down = not down end
    lastAction = now
    M.fired = true
    M.lastScroll = { pd = pd, ld = ld, down = down }
    M.gestureAt = now
    -- Run the work outside the tap callback.  The callback must return fast,
    -- and the glide's frames are serviced by the main run loop - which cannot
    -- run while we are still inside a tap callback with a stream of scroll
    -- events queued up behind us.
    after(0, down and M.show or M.hide)
    return true -- swallow the scroll so the app underneath does not move
  end
  return false
end)
tap:start()

-- re-arm the tap if the system disables it
every(5, function()
  if not tap:isEnabled() then tap:start() end
end)
M.tap = tap

-- --------------------------------------------------------------- niceties ---
if M.cfg.autoHideOnBlur then
  local wf = hs.window.filter.new(false):setAppFilter(M.cfg.app, {})
  wf:subscribe(hs.window.filter.windowUnfocused, function(win)
    if win and isOurs(win) and M.state == "shown" then M.hide() end
  end)
  M.wf = wf -- retained: an unreferenced filter stops delivering events
end

M.hotkey = hs.hotkey.bind({ "cmd", "alt" }, "`", function() M.toggle() end)
hs.autoLaunch(true)
every(5, watchdog)

-- first run: make sure the terminal exists and is parked (invisible)
after(1.0, function()
  if not findWindow() then M.spawn() end
end)

-- ------------------------------------------------------------------ debug ---
function M.debug()
  local w = findWindow()
  local h = frameH(w)
  local scr = M.screen or M.screenHint
  local L = scr and M.lattice[tostring(scr:id())]
  return string.format(
    "state=%s visible=%s app=%s screen=%s lattice=%s collapsed=%s h=%s wpressed=%s used=%s tap=%s",
    M.state,
    tostring(w and w:isVisible()),
    M.cfg.app,
    scr and (tostring(scr:id()) .. "/" .. tostring(scr:name())) or "-",
    L and string.format("floor=%d step=%d", L.floor, L.step) or "-",
    tostring(M.collapsedActual),
    h and string.format("%d", h) or "unreadable",
    tostring(held), tostring(used), tostring(tap:isEnabled()))
end

-- hold ` + scroll down, then hold ` + scroll up, using synthetic events.
-- NOTE: the key events must NOT be tagged with MQ -- the tap skips tagged
-- events (that is how it ignores its own re-posted backtick), so a tagged
-- press would never register as a hold.
function M.selftest()
  local res = {}
  local function tapKey(isDown)
    local e = hs.eventtap.event.newKeyEvent({}, M.cfg.keycode, isDown)
    e:post()
  end
  local function gesture(delta, at)
    after(at, function()
      tapKey(true)
      after(0.05, function()
        hs.eventtap.event.newScrollEvent({ 0, delta }, {}):post()
      end)
      after(0.15, function() tapKey(false) end)
    end)
  end
  res[#res + 1] = "start: " .. M.debug()
  M.hide()
  gesture(-10, 0.9)
  after(2.0, function() res[#res + 1] = "after gesture-down: " .. M.debug() end)
  gesture(10, 2.2)
  after(3.3, function()
    res[#res + 1] = "after gesture-up: " .. M.debug()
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
