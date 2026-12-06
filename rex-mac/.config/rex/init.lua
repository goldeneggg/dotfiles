-- Migrated from tmux, Herdr, Ghostty and iTerm2.

-- tmux (prefix ctrl+t)
-- ctrl+t now starts sequences; pressing it twice passes it through to programs.
rex.bind("ctrl+t>ctrl+t", "pane.send_key", { key = "ctrl+t" })
rex.bind("ctrl+t>ctrl+r", "client.config.reload")
rex.bind("ctrl+t>h", "pane.focus", { direction = "left" })
rex.bind("ctrl+t>j", "pane.focus", { direction = "down" })
rex.bind("ctrl+t>k", "pane.focus", { direction = "up" })
rex.bind("ctrl+t>l", "pane.focus", { direction = "right" })
rex.bind("ctrl+t>shift+h", "pane.resize", { amount = 5, direction = "left" })
rex.bind("ctrl+t>shift+j", "pane.resize", { amount = 5, direction = "down" })
rex.bind("ctrl+t>shift+k", "pane.resize", { amount = 5, direction = "up" })
rex.bind("ctrl+t>shift+l", "pane.resize", { amount = 5, direction = "right" })

-- iTerm2 profile Keyboard Map (hex code of one key)
rex.bind("ctrl+-", "pane.send_key", { key = "ctrl+shift+-" })
rex.bind("ctrl+2", "pane.send_key", { key = "ctrl+space" })
rex.bind("ctrl+3", "pane.send_key", { key = "esc" })
rex.bind("ctrl+4", "pane.send_key", { key = "ctrl+\\" })
rex.bind("ctrl+5", "pane.send_key", { key = "ctrl+]" })
rex.bind("ctrl+6", "pane.send_key", { key = "ctrl+shift+6" })
rex.bind("ctrl+7", "pane.send_key", { key = "ctrl+shift+-" })
rex.bind("ctrl+8", "pane.send_key", { key = "backspace" })
rex.bind("ctrl+tab", "pane.send_key", { key = "tab" })

-- ===== tmux (~/.tmux.conf and the files it sources; prefix ctrl+t) =====
-- Every tmux key binding that Rex can run (ctrl+t>ctrl+r, ctrl+t>h/j/k/l,
-- ctrl+t>shift+h/j/k/l) is already bound above with the same action; by your
-- decision those existing lines are kept and nothing is added here.

-- ===== Herdr (~/.config/herdr/config.toml; prefix ctrl+t) =====
-- No key bindings to migrate.

-- ===== Ghostty (~/.config/ghostty/config.ghostty) =====
-- No key bindings to migrate.

-- ===== iTerm2 (com.googlecode.iterm2.plist) =====
-- The only key map entry (ctrl+tab sends tab, in every profile) is already bound
-- above at ctrl+tab; by your decision that existing line is kept.
