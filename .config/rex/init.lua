-- Rex config, migrated from tmux, Ghostty, kitty and iTerm2.

-- tmux (~/.tmux.conf), prefix ctrl+b
-- rex.bind("alt+tab", "client.tab.next")                                  -- :112
-- rex.bind("alt+shift+tab", "client.tab.previous")                        -- :113
-- rex.bind("alt+l", "pane.send_key", { key = "ctrl+l" })                  -- :229

-- iTerm2 (GlobalKeyMap and profile Keyboard Maps)
-- rex.bind("shift+cmd+left", "client.tab.move", { direction = "backward" }) -- 0xf702-0x320000, action 33
-- rex.bind("shift+cmd+right", "client.tab.move", { direction = "forward" }) -- 0xf703-0x320000, action 34
-- rex.bind("cmd+left", "pane.send_key", { key = "ctrl+a" })               -- 0xf702-0x300000, hex 0x01
-- rex.bind("cmd+right", "pane.send_key", { key = "ctrl+e" })              -- 0xf703-0x300000, hex 0x05
-- rex.bind("cmd+backspace", "pane.send_key", { key = "ctrl+u" })          -- 0x7f-0x100000, hex 0x15
rex.bind("shift+enter", "pane.send_key", { key = "ctrl+j" })            -- 0xd-0x20000, text "\n"
-- rex.bind("alt+backspace", "pane.send_key", { key = "ctrl+w" })          -- 0x7f-0x80000, hex 0x17

-- Move tab left/right
rex.bind("ctrl+shift+cmd+[", "client.tab.move", { direction = "backward" })
rex.bind("ctrl+shift+cmd+]", "client.tab.move", { direction = "forward" })

-- Cmd+Opt+R: rerun the last "pi --session <uuid>" that pi printed on exit
local TERMINAL = "com.superlogical.terminal"
local SHELLS = { zsh = true, bash = true, fish = true, sh = true }

local function terminal(method, args)
  local result, err = rex.block.call(TERMINAL, method, args or {})
  if err ~= nil then error(err, 0) end
  return result
end

-- The last line pi printed as a resume command, searching back from the end.
local function last_pi_resume_line()
  -- Replies are capped at 1 MiB, so ask for one byte and page through the rest.
  local page = terminal("format", { format = "text", trim = true, unwrap = true, max_bytes = 1 })
  local chunk, overlap = 256 * 1024, 4 * 1024
  local stop = page.total or 0
  while page.id and stop > 0 do
    local start = math.max(0, stop - chunk)
    local data = ""
    while start + #data < stop do -- a read can return less than it was asked for
      local part = terminal("blob_read", {
        id = page.id, offset = start + #data, max_bytes = stop - start - #data,
      }).data
      if not part or part == "" then break end
      data = data .. part
    end
    -- Mid-scrollback, the chunk's first byte is usually mid-line: drop that
    -- partial line (the overlap re-reads it whole in the next chunk back) so
    -- a "pi --session" halfway through a line isn't taken as a line start.
    if start > 0 then
      local nl = data:find("\n", 1, true)
      data = nl and data:sub(nl + 1) or ""
    end
    local found
    for line in ("\n" .. data):gmatch("\n(pi [^\n]*)") do
      if line:find(" --session ", 1, true) then found = line end
    end
    if found then return (found:gsub("%s+$", "")) end
    if start == 0 then return nil end
    stop = start + overlap -- a line can straddle two chunks
  end
end

rex.action{
  name     = "resume_pi",
  title    = "Resume Last pi Session",
  keywords = "agent continue",
  run      = function()
    -- Anything but a shell (pi itself, vim, ssh) would get the command as input.
    local fg = terminal("process").foreground
    if not (fg and SHELLS[fg.name]) then
      error("Not at a shell prompt (" .. (fg and fg.name or "nothing") .. " is running)", 0)
    end

    local line = last_pi_resume_line()
    if not line then error("No pi --session line in the scrollback", 0) end

    -- Scrollback is untrusted text: only ever type a bare session UUID.
    local id = line:match("^pi %-%-session (%x+%-%x+%-%x+%-%x+%-%x+)$")
    if not id or #id ~= 36 then
      error("The last pi session needs extra flags; run it by hand: " .. line, 0)
    end

    -- ctrl+u first, so a half-typed command isn't glued to the front.
    terminal("write", { data = "\21pi --session " .. id .. "\r" })
  end,
}

rex.bind("cmd+alt+r", "resume_pi")
