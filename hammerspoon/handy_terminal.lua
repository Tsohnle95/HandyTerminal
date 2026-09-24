-- handy_terminal.lua -- a drop-down terminal that slides down from the top edge
-- of the screen, for macOS (Hammerspoon + kitty).
--
--   hold ` + scroll down  -> the terminal slides down into view, focused
--   hold ` + scroll up    -> it slides back up out of view
--   tap ` alone           -> types a normal backtick
--   cmd+alt+`             -> same as the scroll gesture (fallback toggle)
--
-- It is a plain kitty window running an interactive shell, so you can load
-- whatever you like in it (run hermes, vim, htop...).  The session stays alive
-- while the terminal is parked off-screen.
--
-- Configuration: edit M.cfg below, or create
-- ~/.hammerspoon/handy_terminal_config.lua returning a table of overrides, e.g.
--     return { command = "hermes", slide = 0.4 }
--
-- How the slide works (this is the interesting part; macOS fights you):
--   * macOS never *displays* a visible window above the top of the usable
--     area: it silently pins the top edge to the menu bar.  Writes that move a
--     window above that line are honoured by the accessibility frame while the
--     screen shows nothing (measured: 124 frames of motion, 0px of visible
--     movement) -- so a translation "slide" just appears.
--   * All motion therefore happens in legal geometry: the top edge stays
--     pinned just below the menu bar and the HEIGHT animates from a 24px
--     sliver (kitty refuses to render below 24px) to the open height.
--   * The frames come from a 60fps timer advancing by wall-clock time, capped
--     at maxStep per frame, so a loaded machine slows the slide instead of
--     collapsing it into one jump.  The app is hidden only after a retract has
--     finished: "away" is then really gone, and the way back starts from a
--     legal on-screen sliver with nothing to fight.
--   * The drop is born at full height and hidden immediately, so the shell's
--     startup output lands in a full-height grid; it is parked to the sliver
--     once it has settled.  (Spawned at one row tall, the startup output
--     scrolls away and the first reveal shows an empty panel.)

local M = {}

-- ------------------------------------------------------------------ config --
M.cfg = {
  -- Kitty binary and what to run inside the drop terminal.  "" (the default)
  -- gives a plain interactive shell -- a blank terminal on boot that you load
  -- anything into.  Set a shell fragment to start something on top of it:
  --   command = "hermes"      -- the agent, ready to chat
  -- The fragment runs via /bin/zsh -ic (so your ~/.zshrc PATH applies) and is
  -- followed by "exec /bin/zsh -i", so the terminal stays alive when it exits.
  -- NOTE: never wrap this as `zsh -lic 'exec zsh -il'` -- that sources ~/.zshrc
  -- twice and shows duplicate startup output.
  kitty   = "/Applications/kitty.app/Contents/MacOS/kitty",
  command = "",

  -- window
  title        = "HandyTerminal",
  heightFraction = 0.45,  -- open height as a fraction of the usable screen height
  minHeight    = 280,     -- px, floor for the open height
  maxHeight    = 560,     -- px, ceiling for the open height (0 = no ceiling)
  collapsedHeight = 24,   -- px, height when "away": a thin sliver at the very
                          -- top of the usable area.  The window is never parked
                          -- above the screen: macOS pins a visible window's top
                          -- edge to the usable area and does not *display* it
                          -- above that, so an off-screen "slide" animates in the
                          -- accessibility frame while the screen shows nothing
                          -- (measured: 124 frames of motion, screen frozen).
                          -- All motion therefore happens in legal geometry: the
                          -- top edge stays put and the height animates.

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

  -- appearance
  opacity      = 0.90,    -- background opacity of the drop terminal.  The
                          -- drop inherits kitty.conf, whose glassy 0.6 can
                          -- leave the panel almost invisible over a dark
                          -- wallpaper (measured on a night-sky desktop: the
                          -- panel could not be told apart from the sky).
                          -- 1 = solid, lower = more see-through.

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

local PID_KEY = "handy_terminal_pid"
local MQ = 0x48414E4459 -- "HANDY" marker for our own synthetic key events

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
           collapsedH = math.max(1, M.cfg.collapsedHeight or 3) }
end

-- ------------------------------------------------------------ the terminal --
function isOurs(w)
  local pid = hs.settings.get(PID_KEY)
  local a = w and w:application()
  return (a and pid and a:pid() == pid) and true or false
end

local cache
local function findWindow()
  -- hs.window.allWindows() is a system-wide accessibility sweep (tens to
  -- hundreds of ms on a busy machine) and this runs inside show()/hide()/the
  -- watchdog, i.e. exactly when the slide must start.  Cache the window object;
  -- a closed or replaced window is caught by the cheap check below.
  local pid = hs.settings.get(PID_KEY)
  if not pid then cache = nil return nil end
  if cache then
    local ok, alive = pcall(function()
      local a = cache:application()
      return a and a:pid() == pid and cache:frame() ~= nil
    end)
    if ok and alive then return cache end
  end
  for _, w in ipairs(hs.window.allWindows()) do
    local a = w:application()
    if a and a:pid() == pid then cache = w return w end
  end
  cache = nil
end

local spawnTimer
local function watchForNewWindow(pid, tries)
  tries = tries or 0
  local found
  for _, w in ipairs(hs.window.allWindows()) do
    local a = w:application()
    if a and a:pid() == pid then found = w break end
  end
  if found then
    if spawnTimer then spawnTimer:stop() spawnTimer = nil end
    cache = found
    -- Hide the app right away, but do NOT shrink the window yet: the shell is
    -- still printing its startup output and it should land in a full-height
    -- grid (see M.spawn).  The 5s watchdog shrinks and parks the window on its
    -- next tick -- while the app is hidden, so none of the settling shows.
    found:application():hide()
    trace("drop terminal is up; hiding it while the shell settles")
    M.state = "hidden"
  elseif tries > 200 and spawnTimer then
    -- 200 * 0.05s = 10s
    spawnTimer:stop()
    spawnTimer = nil
    trace("drop terminal never appeared")
  end
end

function M.spawn()
  local g = geom(M.screen)
  -- The shell command.  Run the user's shell rc exactly once (see the config
  -- comment: `zsh -lic 'exec zsh -il'` would source it twice).
  local shell
  if M.cfg.command == nil or M.cfg.command == "" then
    shell = "-e /bin/zsh -i"
  else
    local frag = M.cfg.command .. "; exec /bin/zsh -i"
    frag = frag:gsub("'", "'\\''")
    shell = "-e /bin/zsh -ic '" .. frag .. "'"
  end
  -- Launch detached on purpose: a process held in an hs.task object is killed
  -- when Hammerspoon reloads its config (the task object gets collected), which
  -- would throw the user's session away on every reload.  A plain backgrounded
  -- child survives reloads -- and even quitting Hammerspoon -- until it is
  -- killed or the machine reboots.
  -- Born at FULL open size, hidden immediately (the watcher below hides it as
  -- soon as the window exists): the shell's startup output (prompt, splash)
  -- then lands in a full-height grid instead of scrolling through a one-row
  -- window, so the first reveal shows a real terminal rather than an empty
  -- panel with a lone prompt line at the top.
  local script = string.format(
    "cd ~; %s -o hide_window_decorations=yes -o shell_integration=no-title " ..
    "-o tab_bar_style=hidden -o confirm_os_window_close=0 -o remember_window_size=no " ..
    "-o background_opacity=%.2f " ..
    "-o initial_window_width=%d -o initial_window_height=%d -T %q %s " ..
    ">/dev/null 2>&1 & echo $!",
    M.cfg.kitty, M.cfg.opacity, g.w, g.openH, M.cfg.title, shell)
  trace("spawning drop terminal")
  local out = hs.execute(script) or ""
  local pid = tonumber(out:match("%d+"))
  if pid then
    hs.settings.set(PID_KEY, pid)
    if not spawnTimer then
      local tries = 0
      spawnTimer = hs.timer.doEvery(0.05, function()
        tries = tries + 1
        watchForNewWindow(pid, tries)
      end)
    end
  end
end

function M.kill()
  local pid = hs.settings.get(PID_KEY)
  if pid then
    trace("killing drop terminal pid %d", pid)
    os.execute("kill " .. pid .. " 2>/dev/null")
  end
  hs.settings.set(PID_KEY, nil)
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
  -- always use the screen we were shown on: by the time this runs the window is
  -- off-screen and w:screen() would report a different display
  local g = geom(M.screen or M.screenHint or screenFor())
  M.state = "hiding"
  local h0 = (w:frame().h or g.openH)
  if h0 < g.collapsedH then h0 = g.collapsedH end
  trace("hide: h %d -> %d", h0, g.collapsedH)
  glide(w, g, h0, g.collapsedH, M.cfg.slide, nil, function()
    M.state = "hidden"
    w:setFrame({ x = g.x, y = g.top, w = g.w, h = g.collapsedH })
    -- Only now hide the app: while the window was moving it had to stay visible
    -- (the compositor is the thing doing the animating), and by the time we get
    -- here it is a 24px sliver, so the vanish is invisible.  Hiding it also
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
    trace("hidden")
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
    if not hs.settings.get(PID_KEY) then M.spawn() end
    return
  end
  local app = w:application()
  if app and not app:isHidden() then app:hide() end
  local g = geom(M.screen or M.screenHint or screenFor())
  local f = w:frame()
  if math.abs(f.y - g.top) > 2 or math.abs(f.h - g.collapsedH) > 2 or math.abs(f.x - g.x) > 2 then
    w:setFrame({ x = g.x, y = g.top, w = g.w, h = g.collapsedH })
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
  local wf = hs.window.filter.new(false):setAppFilter("kitty", {})
  wf:subscribe(hs.window.filter.windowUnfocused, function(win)
    if win and isOurs(win) and M.state == "shown" then M.hide() end
  end)
end

M.hotkey = hs.hotkey.bind({ "cmd", "alt" }, "`", function() M.toggle() end)
hs.autoLaunch(true)
hs.timer.doEvery(5, watchdog)

-- first run: make sure the terminal exists and is parked (invisible)
hs.timer.doAfter(1.0, function()
  local w = findWindow()
  if not w then M.spawn() end
end)

-- ------------------------------------------------------------------ debug ---
function M.debug()
  local w = findWindow()
  local f = w and w:frame() or nil
  return string.format("state=%s visible=%s pid=%s frame=%s wpressed=%s used=%s tap=%s",
    M.state,
    tostring(w and w:isVisible()),
    tostring(hs.settings.get(PID_KEY)),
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
