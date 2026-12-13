-- YouNeeK Death Terminal configuration
--
-- Save as ~/.config/death-terminal/config.lua (or $XDG_CONFIG_HOME/...).
-- Print this file at any time with:
--
--     deathterminal --print-default-config > ~/.config/death-terminal/config.lua
--
-- Every value below is the built-in default, so this file changes nothing
-- until you edit it; delete whatever you don't care about. Saving the file
-- reloads it in running terminals (or press Ctrl+Shift+R). Mistakes are
-- reported with file:line in a bar at the top of the window (Esc closes
-- it); a broken file never stops the terminal from starting -- it falls
-- back to the defaults (on reload: keeps the previous working config).
--
-- This is ordinary Lua 5.4, run in a sandbox: string/table/math/utf8 and
-- os.getenv/os.time/os.date are available, io, os.execute and require are
-- not (start with --lua-unsafe to allow them). Options marked (restart)
-- only apply to new terminals. Full reference: docs/CONFIG.md.

-- Window -------------------------------------------------------------------
config.window.rows = 24              -- initial size in cells (restart)
config.window.cols = 80              -- (restart)
config.window.scale = 0              -- UI scale 1-4; 0 = auto from DPI (restart)
config.window.backend = "auto"       -- auto | x11 | wayland | win32 (restart)
config.window.headless = true        -- false = open a window; --gui overrides (restart)
config.window.allow_column_switch = true  -- honour DECCOLM 80/132 switching (CSI ?3h/l; ?40 toggles)

-- Font ---------------------------------------------------------------------
config.font.family = ""              -- fontconfig family; "" = bundled JetBrains Mono
config.font.size = 11                -- points; Ctrl+= / Ctrl+- / Ctrl+0 zoom
config.font.line_height = 1.0        -- cell height multiplier (0.5-3)
config.font.ligatures = true         -- HarfBuzz calt/liga/dlig
config.font.retro = false            -- built-in 8x8 bitmap font

-- Colours ------------------------------------------------------------------
-- Bundled themes: death (built-in default), default (classic ANSI),
-- dracula, gruvbox-dark, nord, solarized-dark, solarized-light
-- (also listed in dt.themes).
config.theme = "death"

-- Individual colours override the theme. Colours are "#rrggbb" or "#rgb";
-- cursor / cursor_text / selection_foreground also accept "none"
-- (= derived from the text under them).
-- config.colors.foreground = "#e0e0e0"
-- config.colors.background = "#000000"
-- config.colors.cursor = "#ff0033"
-- config.colors.cursor_text = "#000000"
-- config.colors.selection_background = "#3b5ba5"
-- config.colors.selection_foreground = "none"
-- config.colors.palette[1] = "#ff5555"         -- one ANSI colour (0-255)
-- config.colors.palette = { [0] = "#000000", "#cd0000", "#00cd00" }
-- config.colors = dt.theme("nord")             -- copy a whole theme...
-- config.colors.background = "#20242c"         -- ...then tweak it

-- Cursor -------------------------------------------------------------------
config.cursor.shape = "block"        -- block | underline | bar (apps can change it)

-- Rendering ----------------------------------------------------------------
config.render.present_mode = "fifo"  -- fifo (vsync) | mailbox | immediate | fifo_relaxed
config.render.max_fps = 120          -- redraw cap while output streams (0 = present mode only)
config.render.read_budget_kb = 1024  -- PTY bytes parsed per batch (16-65536)

-- Scrollback ---------------------------------------------------------------
config.scrollback.lines = 10000      -- history lines (restart)
config.scrollback.scrollbar = true   -- show a thumb while scrolled back
config.scrollback.wheel_lines = 3    -- lines per mouse-wheel notch

-- Selection, clipboard and links -------------------------------------------
config.selection.copy_on_select = false     -- also copy selections to CLIPBOARD
config.selection.word_chars = "-_./~:@%+#?&="  -- extra word characters for double-click
config.clipboard.paste_confirm = true       -- confirm multi-line pastes without bracketed paste
config.clipboard.osc52 = "write"            -- programs may: off | write | read-write the clipboard
config.links.open_command = dt.os == "macos" and "open" or dt.os == "windows" and "" or "xdg-open"  -- "" = default handler

-- Key bindings -------------------------------------------------------------
-- Chords are modifiers (ctrl, shift, alt) plus a key name: letters,
-- digits, f1-f12, page_up, home, insert, equal, minus, plus, kp_add, ...
-- Actions: copy, paste, paste_selection, search, scroll_page_up,
-- scroll_page_down, scroll_line_up, scroll_line_down, scroll_top,
-- scroll_bottom, zoom_in, zoom_out, zoom_reset, select_all,
-- clear_selection, reload_config, ai_accept, ai_dismiss, ai_next, ai_prev,
-- ai_explain, ai_ask (Ctrl+Shift+Q), ssh_palette (Ctrl+Shift+S),
-- share_pane (Ctrl+Shift+H; macOS Cmd+Shift+H, Cmd+H is Hide),
-- share_grant (Ctrl+Shift+G; macOS Cmd+Shift+G), share_kick (F12),
-- share_stop (Ctrl+Shift+Alt+H; macOS Cmd+Shift+Option+H),
-- share_join (Ctrl+Shift+J; macOS Cmd+Shift+J), share_copy (palette: "Share: copy invite").
-- Command palette is Ctrl+Shift+P (macOS Cmd+Shift+P). `false` removes a binding.
config.default_keybindings = true    -- false = start from an empty table
-- config.keys["ctrl+shift+t"] = "search"
-- config.keys["ctrl+shift+c"] = false
-- dt.bind("alt+c", "copy")              -- same thing, as a function

-- Shell --------------------------------------------------------------------
config.shell.program = ""            -- "" = $SHELL, then /bin/sh (restart)
config.shell.args = {}               -- e.g. { "-l" } (restart)
config.shell.env = {}                -- e.g. { EDITOR = "nvim" } (restart)
config.shell.cwd = ""                -- "" = inherit; "~" is expanded (restart)
config.shell.integration = true      -- OSC 133 prompt marks for bash/zsh/fish (restart)

-- Snapshots of the shell's directory, taken when a command starts (OSC 133 C).
-- Ctrl+Alt+T opens the timeline (Cmd+Option+T on macOS). Ctrl+Shift+T stays New Tab.
config.time_travel = {
  enabled = true,
  max_dir_mb = 200,                  -- skip a snapshot above this many megabytes
  retention = 50,                    -- snapshots kept per pane
  ai_summary = true,                 -- one line from the AI when files changed
  excludes = {                       -- gitignore-style; drop ".git/objects" to store git objects
    "node_modules", ".git/objects", "zig-cache", ".zig-cache", "zig-out",
    "target", "__pycache__", ".venv", "venv", "dist",
  },
}

-- Ghost Run (docs/GHOST_RUN.md): Enter on a risky command shows a preview
-- before the shell sees it. y runs it, n / Esc cancels, t snapshots via Time Travel.
-- Enter does not confirm.
config.ghost_run.enabled = true
config.ghost_run.ai_explain = true   -- plain-English note when config.ai is on
-- Assigning patterns replaces the built-in list (an empty list matches nothing):
-- config.ghost_run.patterns = { "rm -r", "git reset --hard", "dd", ">" }

-- AI command suggestions (docs/AI.md) --------------------------------------
config.ai.enabled = true             -- --no-ai overrides
config.ai.endpoint = "builtin"      -- the model built into the app; or any OpenAI-compatible API URL
config.ai.model = "qwen2.5-coder:0.5b"  -- for an API endpoint (the built-in model is set below)
config.ai.reasoning = ""             -- "" = low on api.x.ai, ignored elsewhere; or low | medium | high | xhigh
config.ai.api_key_env = ""           -- NAME of an env var holding the key, e.g. "OPENAI_API_KEY" or "XAI_API_KEY"
config.ai.timeout_ms = 5000          -- give up on a request after this long (x.ai waits at least 15s)
-- Grok 4.7, the model Grok Bot uses. The key stays in the environment:
-- config.ai.endpoint = "https://api.x.ai/v1"   -- or "https://us.api.x.ai/v1"
-- config.ai.model = "grok-4.7"
-- config.ai.api_key_env = "XAI_API_KEY"
-- config.ai.reasoning = "low"        -- ghost text; "high" or "xhigh" thinks longer
-- config.ai.timeout_ms = 20000
-- Built-in AI: Qwen2.5-Coder 0.5B running inside the app (llama.cpp), no
-- server and no network. Release packages bundle the model; otherwise it is
-- downloaded once (about 470 MB) on first use or by "deathterminal --ai-setup".
-- It also answers when a remote endpoint above is down or has no key.
config.ai.builtin = {
  enabled = true,
  model = "",                        -- path to another GGUF file; "" = the bundled model
  threads = 0,                       -- 0 = half the CPU cores, at most 8
  context = 4096,                    -- tokens
  idle_unload_s = 300,               -- free its memory after this long unused (0 = never)
  auto_download = true,              -- fetch the model on first use when it is missing
}
-- Optional extra: when the endpoint is down and the built-in model can't run,
-- use a local Ollama server. "deathterminal --ai-setup --ollama" sets it up.
config.ai.offline = {
  fallback = true,                   -- use the local server when the endpoint is down
  endpoint = "http://127.0.0.1:11434/v1",  -- Ollama; llama.cpp's llama-server works too
  model = "qwen2.5-coder:0.5b",
  autostart = true,                  -- run "ollama serve" in the background when it is down
}
config.ai.debounce_ms = 300          -- typing pause before asking
config.ai.max_tokens = 64            -- per suggestion request
config.ai.explain_max_tokens = 400   -- per "explain last error" answer
config.ai.history = 5                -- previous commands (with exit codes) sent as context
config.ai.output_lines = 20          -- lines of recent output sent as context
config.ai.accept_key = "tab"         -- accepts the ghost text (Esc dismisses)
config.ai.ask.enabled = true         -- Ctrl+Shift+Q / Cmd+Shift+Q: ask about the output
config.ai.ask.max_lines = 200        -- tail of the region sent to the model (1–4000)
-- Speak answers (not ghost text). The key is the env var ELEVENLABS_API_KEY, never this file.
-- Ctrl+Shift+Alt+V (macOS: Cmd+Shift+Option+V) mutes for this window. --no-voice turns it off.
config.ai.voice = {
  enabled = true,
  voice_id = "QMnwdN2oOwNXPcl9oXIl",  -- ElevenLabs voice. Default is Andrew's "GQ" clone.
  model = "eleven_flash_v2_5",
  offline = true,                    -- ElevenLabs unreachable: macOS say / Windows SAPI / espeak
}

-- Muscle memory (local only; see docs/MUSCLE_MEMORY.md) -------------------
-- Repeated command sequences in one project can be saved as a shortcut.
config.muscle_memory.enabled = true
config.muscle_memory.min_repeats = 3 -- same 2..max_len commands, this many times
config.muscle_memory.max_len = 5     -- longest sequence to notice (2-8)

-- SSH (built in, libssh2; see docs/SSH.md) --------------------------------
-- `deathterminal --gui --ssh <profile | ~/.ssh/config alias | user@host[:port]>`
-- or Ctrl+Shift+S in a window to pick a profile.
config.ssh.enabled = true
config.ssh.config_file = "~/.ssh/config"      -- Host aliases read from here ("" = none)
config.ssh.known_hosts = "~/.ssh/known_hosts" -- checked; accepted keys are appended
config.ssh.keepalive_s = 30          -- seconds; 0 = off
-- config.ssh.profiles = {
--   work = {
--     host = "build.example.com",     -- default: the profile name (may be a ~/.ssh/config alias)
--     port = 22, user = "andrew",
--     identity_file = "~/.ssh/id_ed25519",
--     jump = "bastion.example.com",   -- ProxyJump: "[user@]host[:port]", comma-separated
--     env = { LANG = "en_US.UTF-8" }, -- sent if the server's AcceptEnv allows it
--     command = "tmux new -A -s main",-- typed into the remote shell once it starts
--     theme = "dracula",              -- theme for this window
--     forwards = {                    -- toggle at runtime with Ctrl+Shift+S
--       "L 8080:localhost:80",        -- local:  localhost:8080 -> remote's localhost:80
--       "R 9000:localhost:3000",      -- remote: server's :9000 -> our localhost:3000
--       { "D 1080", enabled = false },-- SOCKS4/5 proxy on localhost:1080 (starts off)
--     },
--     keepalive_s = 15, reconnect = true,
--   },
-- }

-- Shared Haunting (docs/SHARING.md) ----------------------------------------
-- Share the focused pane with another Death Terminal. The host listens on
-- the LAN and, unless relay is "off", also dials out to a splice. An empty
-- relay is wss://relay.youneek.xyz. The guest tries the LAN address in the
-- invite, then the relay. The relay never sees plaintext.
config.share.enabled = true          -- false refuses to host; --join still works
config.share.bind = "0.0.0.0"        -- address the host listens on
config.share.port = 0                -- 0 = pick a free port
config.share.advertise = ""          -- "" = LAN IPv4; or a host guests can dial
config.share.relay = ""              -- "" = hosted relay; "off" = LAN only;
                                     -- or "wss://…", or "tcp://host:port"

-- Status bar ---------------------------------------------------------------
-- One row under the grid for plugin segments (YouNeeK Time, git branch, ...).
-- Ctrl+Shift+B toggles it at runtime.
config.status_bar.enabled = true

-- Tabs and split panes (see docs/TABS.md) ---------------------------------
config.tabs.bar = "auto"             -- "auto" (shown with 2+ tabs), "top", "bottom", "hidden"
config.tabs.confirm_close = true     -- ask before closing a pane that runs a program
config.tabs.dim_inactive = 0         -- 0..0.9: fade the panes that don't have the focus
config.tabs.inherit_cwd = true       -- new tabs / panes start in the focused pane's directory
-- Tabs to open at startup (instead of one shell). A pane is { cwd, command,
-- ssh, focus }; a split is { split = "right" | "down", ratio, panes = {...} }.
-- config.layout = {
--   { title = "dev", cwd = "~/src/app", split = "right", ratio = 0.6, panes = {
--       { command = "vim", focus = true },
--       { split = "down", panes = { { command = "htop" }, {} } },
--   } },
--   { title = "prod", ssh = "work" },
-- }

-- Plugins (see docs/PLUGINS.md) -------------------------------------------
-- Plugins live in ~/.config/death-terminal/plugins/<name>/ (manifest.lua +
-- init.lua). They run sandboxed and get only what you grant here.
-- `deathterminal --plugins list` shows what is installed and granted.
config.plugins_enabled = true        -- false (or --no-plugins) loads none
config.plugins_dir = ""              -- "" = $XDG_CONFIG_HOME/death-terminal/plugins
-- config.plugins = {
--   git_branch = { allow = { "exec" }, exec = { "git" } },
--   long_command = { settings = { threshold_s = 10 } },
--   weather = { allow = { "network" }, hosts = { "wttr.in" }, cpu_ms = 50 },
--   noisy = { enabled = false },
-- }
-- YouNeeK Time is bundled (plugins/youneek-time) and on unless you disable it.
-- These settings are the defaults the plugin uses when the block is absent.
config.plugins["youneek-time"] = {
  enabled = true,                     -- false hides the clock
  settings = {
    mode = "youneek",                 -- "youneek" (100 minutes per hour) or "regular"
    hours = 24,                       -- 12 or 24; the hour only, in either mode
    timezone = "",                    -- "" = local, "UTC", or an offset like "-05:00"
    chime = false,                    -- toast on the hour (plugins cannot play a sound)
  },
}

-- Lua tricks ---------------------------------------------------------------
-- if os.getenv("SSH_CONNECTION") then config.theme = "death" end
-- if dt.os == "macos" then config.font.size = 13 end
