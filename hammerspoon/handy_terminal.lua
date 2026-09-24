-- handy_terminal.lua -- a drop-down terminal that slides down from the top edge
-- of the screen, for macOS (Hammerspoon).  The panel runs the Hermes CLI in a
-- plain Terminal.app window.
--
--   hold ` + scroll down  -> the panel slides down into view, focused
--   hold ` + scroll up    -> it slides back up out of view
--   tap ` alone           -> types a normal backtick
--   cmd+alt+`             -> same as the scroll gesture (fallback toggle)
--
-- Why Terminal.app and not kitty: making the panel "gone" works by hiding its
-- whole application, so the panel has to own its app.  With kitty the panel
-- shared the terminal app the user works in: a "New Window" opened from inside
-- the drop landed in the drop's kitty instance, so parking the panel swept the
-- new window away with it, and closing it left the panel showing a blank
-- surface.  Terminal.app is otherwise unused here, so the drop can own it
-- without ever touching the user's kitty windows.  (Point `app` at another
-- terminal in the config if that changes; the module only ever manipulates the
-- window whose title matches `title` -- a window it spawned is identified by
-- id even before its title lands, and a lone window with no readable title is
-- treated as ours as a last resort.)
--
-- How the slide works (this is the interesting part; macOS fights you):
--   * macOS never *displays* a visible window above the top of the usable
--     area: it silently pins the top edge to the menu bar.  Writes that move a
--     window above that line are honoured by the accessibility frame while the
--     screen shows nothing (measured: 124 frames of motion, 0px of visible
--     movement) -- so a translation "slide" just appears.
--   * All motion therefore happens in legal geometry: the top edge stays
--     pinned just below the menu bar and the HEIGHT animates from the
--     collapsed sliver to the open height.
--   * The frames come from a 60fps timer advancing by wall-clock time, capped
--     at maxStep per frame, so a loaded machine slows the slide instead of
--     collapsing it into one jump.  The app is hidden only after a retract has
--     finished: "away" is then really gone, and the way back starts from a
--     legal on-screen sliver with nothing to fight.
--   * Every app clamps its own smallest window (kitty refused below 24px;
--     Terminal sits higher).  After the first park the module measures what the
--     app actually accepted and uses that as the collapsed height from then on.
--   * The drop is born at full height and hidden immediately, so the command
--     (your shell startup, then the agent) starts in a full-height grid; it is
--     parked to the sliver only once it has settled.  Spawned one row tall,
--     the startup output scrolls away and the first reveal shows an empty panel
--     with a lone prompt line.
--
-- Configuration: edit M.cfg below, or create
-- ~/.hammerspoon/handy_terminal_config.lua returning a table of overrides, e.g.
--     return { command = "hermes --continue", slide = 0.4 }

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
  collapsedHeight = 24,   -- px, starting guess for the height when "away".
                          -- The real floor is measured after the first park
                          -- (apps clamp their windows) and used from then on.
                          -- The window is never parked above the screen:
                          -- macOS does not display a visible window above the
                          -- usable area, so all motion is this height reveal
                          -- with the top edge pinned below the menu bar.

  -- motion
  slide        = 0.50,    -- seconds for the slide in / out
  stepInterval = 0.016,   -- seconds between position writes (16ms = 60fps).
                          -- 8ms/125fps is nicer on an idle machine, but the
                          -- frames get serviced late whenever the machine is
                          -- busy (measured 3x late on a loaded system), so 60fps
                          -- with time-based interpolation degrades gracefully.
  maxStep      = 0.08,    -- never advance more than this fraction of the slide
                          -- in one frame.  A late timer callback then makes the
                          -- slide slower instead of collapsing it into a single
                          -- jump (which looks like "it doesn't slide, it just
                          -- appears").
  autoHideOnBlur = false, -- slide away when you click into another app

  -- input
  keycode      = 50,      -- ` / ~ on a US layout
  scrollThreshold = 1,    -- minimum scroll delta to count as a gesture
  cooldown     = 0.30,    -- seconds; ignore further scrolls during a hold
  flip         = false,   -- true if down/up feel inverted on your setup

  -- which screen the drop lives on: "focused" (the screen of the window you are
  -- working in), "mouse" (the screen under the pointer), "primary" (menu bar)
  screen       = "focused",
}

-- user overrides: ~/.hammerspoon/handy_terminal_config.lua
do
  local path = (hs.configdir or (os.getenv("HOME") .. "/.hammerspoon")) .. "/handy_terminal_config.lua"
  local ok, user = pcall(dofile, path)
  if ok and type(user) == "table" then
    for k, v in pairs(user) do M.cfg[k] = v end
  end
end

local logger = hs.logger.new("handy_terminal", "info")
local function trace(fmt, ...)
  local s
  if select("#", ...) > 0 then s = string.format(fmt, ...) else s = fmt end
  M.trace[#M.trace + 1] = string.format("%.0f  %s", hs.timer.secondsSinceEpoch() % 100000, s)
  while #M.trace > 200 do table.remove(M.trace, 1) end
  logger.i(s)
end
M.trace = {}

local MQ = 0x48414E4459 -- "HANDY" marker for our own synthetic key events
local SPAWN_KEY = "handy_terminal_last_spawn"

-- --------------------------------------------------------------- screen math --
local isOurs -- forward declaration (assigned below)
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

-- the drop hangs from the top of the usable area (below the menu bar) and spans
-- the full width of the display
local function geom(scr)
  scr = scr or screenFor()
  local full, usable = scr:fullFrame(), scr:frame()
  local openH = math.floor(usable.h * M.cfg.heightFraction)
  openH = math.max(openH, M.cfg.minHeight)
  if M.cfg.maxHeight and M.cfg.maxHeight > 0 then openH = math.min(openH, M.cfg.maxHeight) end
  local top = usable.y
  return { x = full.x, w = full.w, top = top, openH = openH,
           collapsedH = M.collapsedActual or math.max(1, M.cfg.collapsedHeight or 3) }
end

-- ------------------------------------------------------------ the terminal --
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
  -- title, though: a readable title that does not match is almost always a
  -- window the user opened themselves, and adopting it would park and hide
  -- their session.  (Spawned windows are adopted by window id, so they do not
  -- depend on this branch.)
  local wins
  local ok2 = pcall(function() wins = a:allWindows() end)
  return (ok2 and wins and #wins == 1) and true or false
end

local cache
local spawnBefore -- window ids present just before our last spawn
local function findWindow()
  -- hs.window.allWindows() is a system-wide accessibility sweep (tens to
  -- hundreds of ms on a busy machine) and this runs inside show()/hide()/the
  -- watchdog, i.e. exactly when the slide must start.  Cache the window object;
  -- a closed or replaced window is caught by the cheap check below.
  if cache then
    local ok, alive = pcall(function() return cache:frame() ~= nil and isOurs(cache) end)
    if ok and alive then return cache end
  end
  for _, w in ipairs(hs.window.allWindows()) do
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
  for _, w in ipairs(hs.window.allWindows()) do
    if not newborn then
      local app = w:application()
      if app and app:name() == M.cfg.app then
        local okid, id = pcall(function() return w:id() end)
        if okid and spawnBefore and id and not spawnBefore[id] then newborn = w end
      end
    end
    if not found and isOurs(w) then found = w end
  end
  -- A window that did not exist before the spawn is the newborn: adopt it by
  -- id, which works even while its custom title has not landed yet.
  found = newborn or found
  if found then
    if spawnTimer then spawnTimer:stop() spawnTimer = nil end
    spawnBefore = nil
    cache = found
    local g = geom(M.screen or M.screenHint or screenFor())
    -- Hide the app right away (the window is invisible from here on), then
    -- give the window its full size so the command starts in a full-height
    -- grid.  Park to the sliver only after it has settled: spawned one row
    -- tall, the startup output scrolls away and the reveal shows nothing.
    found:application():hide()
    found:setFrame({ x = g.x, y = g.top, w = g.w, h = g.openH })
    trace("drop terminal is up; settling before parking")
    hs.timer.doAfter(2.0, function()
      if M.state == "hidden" then
        found:setFrame({ x = g.x, y = g.top, w = g.w, h = g.openH })
      end
    end)
    -- Park only after the command has settled: a TUI cold start takes a few
    -- seconds and it should finish that at full size, not mid-shrink.
    hs.timer.doAfter(6.0, function()
      if M.state == "hidden" then
        found:setFrame({ x = g.x, y = g.top, w = g.w, h = g.collapsedH })
        -- The app clamps to its own minimum; read the result back a beat
        -- later, because a frame read taken immediately after the write can
        -- still return the value we asked for while the clamp lands after it.
        hs.timer.doAfter(0.4, function()
          if M.state ~= "hidden" then return end
          local f = found:frame()
          if f and f.h > 0 then M.collapsedActual = math.max(1, math.floor(f.h + 0.5)) end
          found:setFrame({ x = g.x, y = g.top, w = g.w, h = M.collapsedActual or g.collapsedH })
          found:application():hide()
          trace("parked; collapsed height is %dpx", M.collapsedActual or -1)
        end)
      end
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
  if findWindow() then return end
  local cmd = (M.cfg.command and M.cfg.command ~= "") and M.cfg.command or "true"
  -- AppleScript: open a Terminal window, run the command in its shell, and tag
  -- the window with a stable custom title so the module finds it again.
  local script = string.format(
    "osascript -e 'tell application \"%s\"' " ..
    "-e 'set t to do script \"%s\"' " ..
    "-e 'set custom title of t to \"%s\"' " ..
    "-e 'set title displays custom title of t to true' " ..
    "-e 'end tell'",
    M.cfg.app, asEscape(cmd), asEscape(M.cfg.title))
  trace("spawning drop terminal (%s)", M.cfg.app)
  -- Record which windows already exist: the newborn is adopted by id, which
  -- works even if the custom title never lands on it.
  spawnBefore = {}
  for _, w in ipairs(hs.window.allWindows()) do
    local okid, id = pcall(function() return w:id() end)
    if okid and id then spawnBefore[id] = true end
  end
  -- Run it backgrounded on purpose: the first time this runs, macOS may put up
  -- its one-time "wants to control Terminal" consent prompt, and a foreground
  -- osascript would block Hammerspoon's main thread -- freezing the slide and
  -- even config reloads -- until the user answers it.
  local out = hs.execute(script .. " >/dev/null 2>&1 &") or ""
  hs.settings.set(SPAWN_KEY, os.time())
  if not spawnTimer then
    local tries = 0
    spawnTimer = hs.timer.doEvery(0.05, function()
      tries = tries + 1
      watchForNewWindow(tries)
    end)
  end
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

-- -------------------------------------------------------------- the glide --
local smooth = function(t) return t * t * (3 - 2 * t) end

-- Slide the window open/closed by animating its HEIGHT, with the top edge pinned
-- to the top of the usable area.  That geometry is always legal, and legality is
-- the whole ballgame: macOS pins a visible window's top edge to the usable area
-- and simply does not display it above that, so a translation slide above the
-- screen animates in the accessibility frame while the screen shows nothing.
-- onTick(r) is called with the 0..1 progress; onDone() at the end.
local function glide(w, g, h0, h1, dur, onTick, onDone)
  local t0 = hs.timer.secondsSinceEpoch()
  local last, r = t0, 0
  local ticks, firstDelay, seen, distinct = 0, nil, {}, 0
  local tm
  tm = hs.timer.new(M.cfg.stepInterval, function()
    local now = hs.timer.secondsSinceEpoch()
    local e = now - t0
    -- Advance by the time that actually passed, but never by more than maxStep
    -- in a single frame.  A loaded machine services this timer late (measured:
    -- 4 visible frames instead of 22, the window jumping from parked to open);
    -- capping the per-frame advance turns that into a slower slide, while an
    -- idle machine still gets a frame every stepInterval.
    r = math.min(1, r + math.min(M.cfg.maxStep or 0.10, (now - last) / dur))
    last = now
    if e > dur * 2.0 then r = 1 end  -- cannot deliver frames at all: finish
    local h = math.floor(h0 + (h1 - h0) * smooth(r) + 0.5)
    ticks = ticks + 1
    if not firstDelay then firstDelay = now - t0 end
    if not seen[h] then seen[h] = true distinct = distinct + 1 end
    w:setFrame({ x = g.x, y = g.top, w = g.w, h = h })
    if onTick then onTick(r, h) end
    if r >= 1 then
      tm:stop()
      -- How the animation actually ran, for support: frame count, distinct
      -- positions, when the first frame landed, and the gesture -> start delay.
      local lat = M.gestureAt and (t0 - M.gestureAt) * 1000 or nil
      M.gstats = string.format("h %d -> %d: %d frames in %.2fs, %d distinct h, first frame +%.0fms%s",
        h0, h1, ticks, now - t0, distinct, (firstDelay or 0) * 1000,
        lat and string.format(", gesture->start %.0fms", lat) or "")
      hs.settings.set("handy_terminal_last_glide", M.gstats)
      if onDone then onDone() end
    end
  end)
  tm:start()
  M.timer = tm
  return tm
end

local function stopGlide()
  if M.timer then pcall(function() M.timer:stop() end) M.timer = nil end
end

-- ------------------------------------------------------------------ states --
M.state = "hidden"          -- hidden | showing | shown | hiding
M.screen = nil              -- screen the drop lives on (remembered at show time)
M.prevWindow = nil          -- to restore focus after a retract

function M.show()
  if M.state == "shown" or M.state == "showing" then return end
  local w = findWindow()
  if not w then
    M.spawn()
    return
  end
  stopGlide()
  -- screenFor() runs an accessibility query; the 5s watchdog and the hold key
  -- both keep a fresh answer in M.screenHint so the slide can start without
  -- that stall.  If the answer is missing or older than 1.5s (the focus moved
  -- right before the gesture), resolve it now rather than opening on the
  -- screen the user just left.
  local scr = M.screenHint
  local now = hs.timer.secondsSinceEpoch()
  if not scr or not M.hintAt or (now - M.hintAt) > 1.5 then
    scr = screenFor()
    M.screenHint, M.hintAt = scr, now
  end
  local g = geom(scr)
  M.screen = scr
  M.state = "showing"
  -- remember where focus was, so we can hand it back on retract
  local focused = hs.window.focusedWindow()
  if focused and not isOurs(focused) then M.prevWindow = focused end
  trace("show: h %d -> %d", g.collapsedH, g.openH)
  -- The window already sits in its legal collapsed state (a sliver at the top),
  -- so there is nothing to park: make sure it is visible and in front, then
  -- animate the height open.
  w:setFrame({ x = g.x, y = g.top, w = g.w, h = g.collapsedH })
  w:application():unhide()
  w:raise()
  w:focus()
  glide(w, g, g.collapsedH, g.openH, M.cfg.slide, nil, function()
    M.state = "shown"
    if w and w:isVisible() then w:focus() end
    trace("shown")
  end)
end

function M.hide()
  if M.state == "hidden" or M.state == "hiding" then return end
  local w = findWindow()
  if not w then M.state = "hidden" return end
  stopGlide()
  -- always use the screen we were shown on: once the window is parked the app
  -- is hidden and w:screen() can report a different display
  local g = geom(M.screen or M.screenHint or screenFor())
  M.state = "hiding"
  local h0 = (w:frame().h or g.openH)
  if h0 < g.collapsedH then h0 = g.collapsedH end
  trace("hide: h %d -> %d", h0, g.collapsedH)
  glide(w, g, h0, g.collapsedH, M.cfg.slide, nil, function()
    M.state = "hidden"
    w:setFrame({ x = g.x, y = g.top, w = g.w, h = g.collapsedH })
    -- read the clamped height back a beat later (see watchForNewWindow);
    -- bail if a new show started meanwhile -- a mid-slide frame would
    -- masquerade as the clamped height
    hs.timer.doAfter(0.4, function()
      if M.state ~= "hidden" then return end
      local f = w:frame()
      if f and f.h > 0 then M.collapsedActual = math.max(1, math.floor(f.h + 0.5)) end
    end)
    -- Only now hide the app: while the window was moving it had to stay visible
    -- (the compositor is the thing doing the animating), and by the time we get
    -- here it is a small sliver, so the vanish is invisible.  Hiding it also
    -- means "away" really is gone, and since the window is never above the
    -- usable top there is no on-screen constraint to fight on the way back.
    w:application():hide()
    local pw = M.prevWindow
    M.prevWindow = nil
    if pw then
      pcall(function()
        if pw:isVisible() then pw:focus() else pw:application():activate() end
      end)
    end
    trace("hidden (collapsed %dpx)", M.collapsedActual or -1)
  end)
end

function M.toggle()
  if M.state == "shown" or M.state == "showing" then M.hide() else M.show() end
end

-- ------------------------------------------------------- keep the OS honest --
-- macOS re-applies the on-screen constraint to a *settled* window it thinks is
-- off screen; keep the parked window hidden and parked.
local function watchdog()
  -- Resolve the target screen here (every 5s) rather than in show(): it is an
  -- accessibility query, and running it while the user waits for the slide adds
  -- a visible delay before the first frame.
  M.screenHint = screenFor()
  M.hintAt = hs.timer.secondsSinceEpoch()
  if M.state ~= "hidden" then return end
  local w = findWindow()
  if not w then
    -- the window is gone (closed, or the app quit): bring it back, but never
    -- spam-respawn if the launch is failing
    local last = hs.settings.get(SPAWN_KEY) or 0
    if os.time() - last > 30 then M.spawn() end
    return
  end
  local app = w:application()
  if app and not app:isHidden() then app:hide() end
  local g = geom(M.screen or M.screenHint or screenFor())
  local f = w:frame()
  if math.abs(f.y - g.top) > 2 or math.abs(f.h - g.collapsedH) > 2 or math.abs(f.x - g.x) > 2 then
    w:setFrame({ x = g.x, y = g.top, w = g.w, h = g.collapsedH })
    -- the app clamps to its own minimum size: remember what it actually took
    -- (bail if a show started meanwhile -- mid-slide frames are not a clamp)
    hs.timer.doAfter(0.4, function()
      if M.state ~= "hidden" then return end
      local f2 = w:frame()
      if f2 and f2.h > 0 then M.collapsedActual = math.max(1, math.floor(f2.h + 0.5)) end
    end)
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
      held, used = true, false
      heldFlags = { shift = flags.shift or nil }
      -- The user is about to gesture: refresh the target screen now.  This is
      -- an accessibility query, but at this point there are still hundreds of
      -- ms before the first scroll lands (and it runs outside the tap
      -- callback), so the drop comes down on the screen the user is actually
      -- on instead of whichever screen was focused up to 5s ago.
      hs.timer.doAfter(0, function()
        M.screenHint = screenFor()
        M.hintAt = hs.timer.secondsSinceEpoch()
      end)
      return true
    else
      if not held then return true end
      held = false
      if not used then postBacktick() end
      return true
    end
  end
  if t == D.scrollWheel then
    if not held then return false end
    used = true
    local now = hs.timer.secondsSinceEpoch()
    if now - lastAction < M.cfg.cooldown then return true end
    -- a gesture is user activity: discourage the system from throttling our
    -- timers right when the slide needs every frame it can get
    pcall(hs.caffeinate.declareUserActivity)
    local idx = hs.eventtap.event.properties
    local pd = e:getProperty(idx.scrollWheelEventPointDeltaAxis1) or 0
    local ld = e:getProperty(idx.scrollWheelEventDeltaAxis1) or 0
    local d = (pd ~= 0) and pd or ld
    if math.abs(d) < M.cfg.scrollThreshold then return true end
    local down = (d < 0)  -- negative = content scrolls down (natural on trackpads)
    if M.cfg.flip then down = not down end
    lastAction = now
    M.lastScroll = { pd = pd, ld = ld, down = down }
    M.gestureAt = now
    -- Run the work outside the tap callback.  The callback must return fast, and
    -- the glide's frames are serviced by the main run loop - which cannot run
    -- while we are still inside a tap callback, with a stream of scroll events
    -- queued up behind us.
    hs.timer.doAfter(0, down and M.show or M.hide)
    return true -- swallow the scroll so the app underneath does not move
  end
  return false
end)
tap:start()

-- re-arm the tap if the system disables it
hs.timer.doEvery(5, function()
  if not tap:isEnabled() then tap:start() end
end)
M.tap = tap

-- --------------------------------------------------------------- niceties ---
if M.cfg.autoHideOnBlur then
  local wf = hs.window.filter.new(false):setAppFilter(M.cfg.app, {})
  wf:subscribe(hs.window.filter.windowUnfocused, function(win)
    if win and isOurs(win) and M.state == "shown" then M.hide() end
  end)
end

M.hotkey = hs.hotkey.bind({ "cmd", "alt" }, "`", function() M.toggle() end)
hs.autoLaunch(true)
hs.timer.doEvery(5, watchdog)

-- first run: make sure the terminal exists and is parked (invisible)
hs.timer.doAfter(1.0, function()
  if not findWindow() then M.spawn() end
end)

-- ------------------------------------------------------------------ debug ---
function M.debug()
  local w = findWindow()
  local f = w and w:frame() or nil
  return string.format("state=%s visible=%s app=%s collapsed=%s frame=%s wpressed=%s used=%s tap=%s",
    M.state,
    tostring(w and w:isVisible()),
    M.cfg.app,
    tostring(M.collapsedActual),
    f and string.format("%.0f,%.0f %.0fx%.0f", f.x, f.y, f.w, f.h) or "-",
    tostring(held), tostring(used), tostring(tap:isEnabled()))
end

-- hold ` + scroll down, then hold ` + scroll up, using synthetic events.
-- NOTE: the key events must NOT be tagged with MQ -- the tap skips tagged
-- events (that is how it ignores its own re-posted backtick), so a tagged press
-- would never register as a hold.
function M.selftest()
  local res = {}
  local function step(d, fn) hs.timer.doAfter(d, fn) end
  local function tapKey(isDown)
    local e = hs.eventtap.event.newKeyEvent({}, M.cfg.keycode, isDown)
    e:post()
  end
  local function gesture(delta, at)
    step(at, function()
      tapKey(true)
      step(0.05, function()
        hs.eventtap.event.newScrollEvent({ 0, delta }, {}):post()
      end)
      step(0.15, function() tapKey(false) end)
    end)
  end
  res[#res + 1] = "start: " .. M.debug()
  M.hide()
  gesture(-10, 0.9)
  step(2.0, function() res[#res + 1] = "after gesture-down: " .. M.debug() end)
  gesture(10, 2.2)
  step(3.3, function()
    res[#res + 1] = "after gesture-up: " .. M.debug()
    M.selftestResult = res
    hs.printf("%s", "[handy_terminal] selftest: " .. table.concat(res, " | "))
  end)
  return res
end

return M
