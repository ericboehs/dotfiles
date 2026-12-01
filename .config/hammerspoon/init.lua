-- hs CLI (/Applications/Hammerspoon.app/Contents/Frameworks/hs/hs -c '...'),
-- used by scripts such as ~/tmp/canvas-demo/bin/rec to load helpers on demand.
require("hs.ipc")

-- Per-app key remaps: while an app is frontmost, a chord it doesn't use
-- becomes one it does.
local remaps = {
  ["com.microsoft.teams2"] = {
    -- accept-audio-call -> toggle mute
    { from = { { "cmd", "shift" }, "a" }, to = { { "cmd", "shift" }, "m" } },
    -- accept-video-call -> toggle video
    { from = { { "cmd", "shift" }, "v" }, to = { { "cmd", "shift" }, "o" } },
    -- Zoom muscle memory -> start/stop screen share
    { from = { { "cmd", "shift" }, "s" }, to = { { "cmd", "shift" }, "e" } },
  },
}

-- Bind every remap up front, disabled; the watcher below turns on the set
-- belonging to whichever app just came forward.
local hotkeys = {}
for bundleID, entries in pairs(remaps) do
  hotkeys[bundleID] = hs.fnutils.map(entries, function(entry)
    local mods, key = table.unpack(entry.to)
    local send = function()
      hs.eventtap.keyStroke(mods, key)
    end
    return hs.hotkey.new(entry.from[1], entry.from[2], send, nil, send)
  end)
end

local function enableFor(bundleID)
  for id, keys in pairs(hotkeys) do
    for _, hotkey in ipairs(keys) do
      if id == bundleID then hotkey:enable() else hotkey:disable() end
    end
  end
end

-- When Ghostty comes forward, raise the Canvas web app (pi canvas SSB) to
-- sit just under it. raise() reorders windows without activating Canvas, so
-- Cmd-Tab's recent-apps order stays Ghostty -> whatever you came from.
-- Skipped when Canvas isn't running, is minimized, or lives on another Space.
local GHOSTTY = "com.mitchellh.ghostty"
local CANVAS = "com.apple.Safari.WebApp.A42DF758-2FD4-4F88-A88F-A242DF442431"

local function bringCanvasAlong()
  local canvas = hs.application.get(CANVAS)
  if not canvas then return end
  local win = canvas:mainWindow()
  if not win or win:isMinimized() or not win:isVisible() then return end
  local spaces = hs.spaces.windowSpaces(win) or {}
  if not hs.fnutils.contains(spaces, hs.spaces.focusedSpace()) then return end
  win:raise()
end

appWatcher = hs.application.watcher.new(function(_, event, app)
  if event == hs.application.watcher.activated then
    enableFor(app:bundleID())
    if app:bundleID() == GHOSTTY then bringCanvasAlong() end
  end
end)
appWatcher:start()

local front = hs.application.frontmostApplication()
if front then enableFor(front:bundleID()) end

hs.alert.show("Hammerspoon config loaded")
