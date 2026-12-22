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
