# AI command suggestions

YouNeeK Death Terminal suggests how to finish the command you are typing and can
explain why the last command failed. By default it runs a small model
**built into the app** (Qwen2.5-Coder 0.5B Instruct on llama.cpp), so it works
on any computer with no server, no account and no network. It can also talk to
any **OpenAI-compatible chat/completions endpoint** (Grok, OpenAI, Ollama, ...)
over HTTP/JSON with SSE streaming; the built-in model then answers whenever
that endpoint is unreachable.

No `config.lua` is required. With no file, the terminal uses the death theme and the built-in AI. It does not create a config file for you.

When the built-in model is not there yet (a build without it, before the first download finishes) the badge shows the download, and the first failure explains how to fetch it with `deathterminal --ai-setup`. With an Ollama endpoint and nothing listening on that port, the first suggestion attempt shows the small **AI offline** badge and one hint: Ollama is not running, and the next command is `ollama pull qwen2.5-coder:0.5b`. You can keep typing. Esc dismisses the hint. It is not shown again that session.

If Ollama is running but `qwen2.5-coder:0.5b` is not pulled, the hint names that model and the same pull command, instead of a bare HTTP status. `deathterminal --doctor` prints the same facts without opening a window: config found or not, built-in model present or not, Ollama reachable or not, and whether `ELEVENLABS_API_KEY` is set. The key's value is never printed.

`deathterminal --henad` is a chat on top of the same check: Henad, the setup assistant, explains what is wrong and suggests the next command, offline on local Ollama and online (your own Henad account) once you are connected. See [HENAD.md](HENAD.md).

> **Why HTTP and not gRPC.** The original README planned a gRPC AI
> service. That plan is dropped: the OpenAI-style HTTP/JSON API is what
> Ollama, llama.cpp's server, vLLM, LM Studio, OpenAI, Groq, OpenRouter and
> friends all speak, it needs no code generation or extra C dependency
> (only Zig's `std.http` and `std.json`), and it streams fine over SSE.
> There is no gRPC code in the tree.

## Built-in AI (default)

`config.ai.endpoint = "builtin"` (the default) runs the model inside the terminal:

- **Engine:** llama.cpp (MIT, vendored in `vendor/llama.cpp`, see its VENDOR.md) compiled by `zig build` for every release target, CPU only: NEON on Apple Silicon and ARM Linux, AVX2/FMA on x86-64 (a CPU without AVX2 is detected at run time and skips the built-in model; Grok or Ollama still work). It adds about 6 MB to the binary.
- **Model:** [Qwen2.5-Coder-0.5B-Instruct](https://huggingface.co/Qwen/Qwen2.5-Coder-0.5B-Instruct-GGUF) Q4_K_M GGUF (Apache-2.0, 469 MiB), a separate file, never in git. Release packages bundle it (macOS .app `Contents/Resources/share/death-terminal/models`, Windows `models\` next to the exe, AppImage / .deb / .rpm / tarball `share/death-terminal/models`). Builds without it (install.sh, nightly, `zig build`) download it once to the data folder, verifying its SHA-256: `~/Library/Application Support/death-terminal/models`, `~/.local/share/death-terminal/models` (or `$XDG_DATA_HOME`), `%LOCALAPPDATA%\death-terminal\models`. The download starts on the first AI request (the badge shows **AI: downloading N%**) or explicitly with `deathterminal --ai-setup`. After that nothing touches the network.
- **Threads and memory:** the model loads on first use (about 0.3 to 1.3 s), runs on its own threads (half the cores, at most 8) and is freed after 5 idle minutes. Requests run on the AI worker thread and stream tokens to the ghost text and answers like any provider; typing, rendering and the shell never wait for it. A new keystroke cancels the running generation.
- **Speed** (x86-64 Linux box, 4 threads, no network): first token 0.2 to 0.4 s after the prompt, about 20 to 50 tokens/s. Apple Silicon is faster.

```lua
config.ai.builtin = {
  enabled = true,
  model = "",              -- another GGUF file; "" = the bundled / downloaded Qwen model
  threads = 0,             -- 0 = half the CPU cores, at most 8
  context = 4096,
  idle_unload_s = 300,     -- free the memory after this long unused (0 = never)
  auto_download = true,    -- fetch the model on first use when it is missing
}
```

Who answers, in order: the configured endpoint when it is an API that is reachable and has its key (e.g. Grok with `XAI_API_KEY`), else the built-in model, else Ollama (if `config.ai.offline` is set up), else **AI offline**. The badge says **AI: Grok**, **AI: built-in**, **AI: local** (Ollama) or **AI offline**. `DT_AI_MODEL=/path/model.gguf` overrides the model file for one run; `DT_AI_DEBUG=1` prints llama.cpp errors.

## Offline AI with Ollama (optional)

The built-in model covers offline use. Ollama is an optional extra, e.g. for bigger models or a GPU:

```sh
deathterminal --ai-setup            # downloads the built-in model if it is missing
deathterminal --ai-setup --ollama   # also installs Ollama if needed, starts it, pulls its model
deathterminal --ai-setup --dry-run  # only list the steps
deathterminal --doctor              # only report
```

`--ai-setup --ollama` uses Homebrew (or downloads Ollama.app into /Applications) on macOS, the official install script on Linux (it may ask for sudo, and needs `zstd`), and winget on Windows. Then it starts `ollama serve` and runs `ollama pull qwen2.5-coder:0.5b` (about 400 MB). After that the model needs no network.

When `config.ai.endpoint` is a remote API, a local Ollama server is the last **offline fallback**, after the built-in model:

```lua
config.ai.offline = {
  fallback = true,                         -- use the local server when the endpoint is down
  endpoint = "http://127.0.0.1:11434/v1",  -- Ollama; llama.cpp's llama-server works too
  model = "qwen2.5-coder:0.5b",
  autostart = true,                        -- run "ollama serve" in the background when it is down
}
```

- The fallback is used when the remote endpoint does not answer (no network, DNS failure, timeout), returns an error before any text, or its key variable (`config.ai.api_key_env`) is unset. A request that already streamed text is never switched halfway.
- While the remote endpoint backs off (5 s, doubling to 60 s), every request goes straight to the local model, so nothing waits on a dead network.
- If nothing listens on port 11434 and the `ollama` command exists (on PATH, Homebrew, or inside Ollama.app), the terminal runs `ollama serve` once per session on its AI thread and waits up to 8 s. It keeps running after the terminal exits, like the Ollama app.
- Local requests get at least 30 s, because the first one after a start loads the model. All of this happens on the AI worker thread; the terminal never waits for it.
- The badge and status bar say who answers: **AI: Grok** (or **AI: OpenAI**, **AI: online**), **AI: local**, **AI thinking**, **AI offline** (nothing could answer), **AI off**.

The built-in model replaced Ollama as the default because it needs nothing installed. Ollama (or `llama-server`, LM Studio, ...) still works as `config.ai.offline.endpoint` or as the main endpoint.

## Using it

| Key | What it does |
| --- | --- |
| *(type, then pause ~300 ms)* | A dim **ghost text** completion appears after the cursor |
| `Tab` | Accept the ghost text (`config.ai.accept_key` changes the key) |
| `Esc` | Dismiss it |
| `Alt+]` / `Alt+[` | Next / previous alternative (the `(1/3)` counter shows when there are several) |
| `Ctrl+Shift+A` | **Explain / fix the last error**: an overlay at the top with the cause and a corrected command (`Esc` closes it) |
| `Ctrl+Shift+Q` | **Ask the Output**: a prompt bar. The question goes to the model with the selection, else the last command's output, else the visible screen. The answer is an overlay; cited lines are highlighted and `Down` / `Enter` jump between them (`Esc` closes). On macOS this is `Cmd+Shift+Q`. `Cmd+Q` still quits; Shift is required so the two chords do not collide |
| `Ctrl+Shift+Alt+V` | Mute or unmute **read-aloud**. macOS: `Cmd+Shift+Option+V`. The command palette entry is “AI: mute or unmute voice”. `--no-voice` or `config.ai.voice.enabled = false` turns it off |

## Speaks in your voice

Finished answers are spoken. That is explain-last-error, Ask the Output, the Ghost Run note, and the one-line Time Travel summary. Ghost-text completions are not spoken. A new answer, or `Esc`, stops the clip that is playing. The terminal does not wait on the network or the player.

```lua
config.ai.voice = {
  enabled = true,
  voice_id = "QMnwdN2oOwNXPcl9oXIl",  -- ElevenLabs voice. Default is Andrew's "GQ" clone.
  model = "eleven_flash_v2_5",
}
```

The API key is the environment variable `ELEVENLABS_API_KEY` only. It is not a config field, and it is not written into logs or the request URL. The request is `POST https://api.elevenlabs.io/v1/text-to-speech/<voice_id>?output_format=mp3_44100_128` with header `xi-api-key` and JSON `{"text","model_id"}`. Text is redacted with the same pass as other AI calls, code fences and ANSI are removed, and the clip is capped at 1200 characters.

If the key is missing, speech is skipped and one short hint is shown for that window. If ElevenLabs does not answer (offline), the system voice speaks instead: `say` on macOS, System.Speech (SAPI) on Windows, and `espeak-ng`, `espeak` or `festival` on Linux. The text goes through a temp file, not a command line. ElevenLabs is then skipped for a minute so speech starts at once. Mute and `Esc` stop it the same way. `config.ai.voice.offline = false` keeps it silent instead.

Playback is local: `afplay` on macOS; on Linux `paplay`, then `ffplay -nodisp -autoexit`, then `mpg123 -q` (a player that exits immediately is skipped); on Windows, PowerShell `System.Windows.Media.MediaPlayer`. If none of those starts, speech is skipped.

On a Mac, a terminal you launched yourself sees variables from `~/.zshrc`:

```sh
export ELEVENLABS_API_KEY='your-key'
```

The `.app` opened from Finder does not load that file. Set it for GUI launches with `launchctl setenv ELEVENLABS_API_KEY your-key`, then quit and reopen the app. That lasts until you log out.

- Nothing is ever inserted without your accept. Ghost text is drawn by the
  renderer only; the shell never sees it.
- When no suggestion is showing, `Tab`, `Esc` and `Alt+]` go to the shell
  exactly as before (so shell completion still works).
- Typing the next characters of a suggestion keeps the rest of it; typing
  something else drops it and asks again after the pause.
- Suggestions are shown only at a prompt on the normal screen (never in
  vim, less, htop ... on the alternate screen) and only when the cursor is
  at the end of the line.
- `select_all` moved from `Ctrl+Shift+A` to `Ctrl+Shift+Alt+A`.

### Offline

The corner badge and the status bar share one label:

- **AI thinking** while a suggestion, explanation, Ghost Run note, summary, or Ask the Output request is in flight
- **AI ready** when the endpoint is up and nothing is in flight
- **AI offline** when the endpoint is unreachable, times out, or returns an error
- **AI off** when `config.ai.enabled` is false or the process was started with `--no-ai`

The first time the label becomes **AI offline** in a session, one hint names the next command (Ollama not running, or `ollama pull` when the model is missing). Esc dismisses it. It is not shown again. Suggestion requests back off (5 s, doubling up to
60 s) so a missing server costs nothing. An explicit `Ctrl+Shift+A` always
tries and, if it fails, says so in the overlay. **Ask the Output** (`Ctrl+Shift+Q`) does the same: the bar and the overlay both say **AI offline**. The label returns to **AI ready** after
the next successful request.

## Setup

Ollama (default):

```sh
ollama serve &               # if it is not already running as a service
ollama pull qwen2.5-coder:0.5b
```

Anything else OpenAI-compatible, in `config.lua`:

```lua
config.ai.endpoint = "https://api.openai.com/v1"
config.ai.model = "gpt-4o-mini"
config.ai.api_key_env = "OPENAI_API_KEY"   -- the NAME of the variable
```

Grok 4.7 (the model Grok Bot uses) on the xAI API. `api.x.ai` and
`us.api.x.ai` are sent to `/v1/responses`, not `/chat/completions`:

```lua
config.ai.endpoint = "https://api.x.ai/v1"  -- or "https://us.api.x.ai/v1"
config.ai.model = "grok-4.7"
config.ai.api_key_env = "XAI_API_KEY"
config.ai.reasoning = "low"                 -- low | medium | high | xhigh
config.ai.timeout_ms = 20000
```

`reasoning` defaults to `low` on those hosts (empty in the config means
that) and is ignored everywhere else. grok-4.7 cannot turn reasoning off;
`high` is the server default and is too slow for ghost text. Live search
is forced off, and the response is not stored. Reasoning text is dropped;
only the visible answer becomes ghost text or the explain overlay.
`ai.max_tokens` is sent as `max_output_tokens`, which caps that visible
answer; reasoning tokens are not counted against it. xAI hosts wait at
least 15 seconds even when `timeout_ms` is lower, because the model
thinks before the first token. A higher `timeout_ms` (up to 600000) is
used as-is.

The API key is read from that environment variable when a request is made.
It is never stored in the config; a value that looks like a key (e.g.
`sk-...`) in `api_key_env` is rejected with an error. The key is sent only as
`Authorization: Bearer ...` to the configured endpoint, and redirects are
not followed.

All options (see also [CONFIG.md](CONFIG.md)):

| Option | Default | Meaning |
| --- | --- | --- |
| `ai.enabled` | `true` | Master switch (`--no-ai` overrides) |
| `ai.endpoint` | `http://localhost:11434/v1` | Base URL (http or https). `{endpoint}/chat/completions`, or `{endpoint}/responses` on api.x.ai and us.api.x.ai |
| `ai.model` | `qwen2.5-coder:0.5b` | Model name sent to the server (`grok-4.7` on xAI) |
| `ai.reasoning` | `""` | `""` = `low` on api.x.ai, ignored elsewhere; or `low`, `medium`, `high`, `xhigh` |
| `ai.api_key_env` | `""` | Name of the env var holding the key (`""` = no auth; `XAI_API_KEY` for Grok) |
| `ai.timeout_ms` | `5000` | Give up after this long (200–600000). x.ai waits at least 15s |
| `ai.debounce_ms` | `300` | Typing pause before asking |
| `ai.max_tokens` | `64` | Visible tokens per suggestion. On xAI this is `max_output_tokens` |
| `ai.explain_max_tokens` | `400` | Tokens per explain answer |
| `ai.history` | `5` | Previous commands (with exit codes) sent as context |
| `ai.output_lines` | `20` | Lines of recent output sent as context |
| `ai.accept_key` | `"tab"` | Chord that accepts the ghost text |
| `ai.ask.enabled` | `true` | Ask the Output (`Ctrl+Shift+Q` / `Cmd+Shift+Q`) |
| `ai.ask.max_lines` | `200` | Tail of the region sent with the question (1–4000). Longer output is chunked; the note says which lines were omitted |
| `shell.integration` | `true` | Load the OSC 133 shell integration (restart) |

## What is sent

Every request contains, after redaction:

- the command line typed so far,
- the working directory (from OSC 7),
- the last `ai.history` commands and their exit codes,
- the tail of the last command's output (`ai.output_lines` lines), or the
  screen above the prompt when the shell sends no marks,
- the shell name and OS.

**Redaction** (`src/ai/redact.zig`, with its own test suite) runs on all of
it before it leaves the process and replaces with `[REDACTED]`:

- provider tokens: OpenAI `sk-...`, GitHub `ghp_/gho_/ghu_/ghs_/ghr_/github_pat_`,
  GitLab `glpat-`, AWS `AKIA/ASIA...`, Slack `xox?-`, Google `AIza...`,
  Hugging Face `hf_`, npm `npm_`, JWTs,
- PEM private key blocks,
- `Authorization: Bearer/Basic/token ...` credentials,
- `password=`, `token: ...`, `"api_key": "..."` style assignments and
  env-looking `UPPER_SNAKE=value` assignments (except harmless ones such as
  `PATH`, `HOME`, `EDITOR`),
- `--password x`, `sshpass -p x`, `mysql -pSECRET`, `scheme://user:pass@host`,
- long random-looking strings (≥32 characters mixing cases and digits).

Ordinary commands (git SHAs, `docker -p 8080:80`, `mkdir -p`, paths) are
left alone; the tests list the cases.

## Shell integration (OSC 133)

To know exactly what you typed, where each command's output starts and how
it exited, the shell marks its prompt with OSC 133 (`A` prompt start, `B`
input start, `C` command start, `D;<exit>` finished) and reports the
directory with OSC 7. YouNeeK Death Terminal ships snippets for bash, zsh and fish
in [`shell-integration/`](../shell-integration) and **injects them
automatically** (`shell.integration = true`):

- **bash**: started as `bash --rcfile <runtime dir>/bashrc`, which sources
  your `~/.bashrc` and then the snippet. Skipped when `shell.args` is set
  (e.g. `{ "-l" }`), so custom invocations are left alone.
- **zsh**: `ZDOTDIR` points at a directory whose `.zshenv` restores your
  `ZDOTDIR`, sources your `.zshenv`, then installs `precmd`/`preexec` hooks;
  your `.zshrc` etc. load normally afterwards.
- **fish**: `--init-command "source .../fish.fish"`. fish 4 already emits
  the command marks and OSC 7, so only the prompt marks are added there.

The runtime directory is `$XDG_RUNTIME_DIR/deathterminal` or
`/tmp/deathterminal-<uid>` (mode 0700; refused if someone else owns it).
To source a snippet yourself instead (e.g. with `shell.integration = false`
or over ssh; sourcing it twice is harmless):

```sh
deathterminal --print-shell-integration bash > ~/.config/deathterminal/bash.sh
echo '[ "$TERM_PROGRAM" = DeathTerminal ] && . ~/.config/deathterminal/bash.sh' >> ~/.bashrc
```

Without the marks (other shells, a remote host without the snippet)
suggestions still work: the input is guessed from the cursor row (the text
after the first `$ `, `# `, `% `, `> `, `❯ ` prompt ending) and the recent
screen is used as context. Explain then describes the visible output.

## How it works

- `src/ai/openai.zig`: blocking client (`stream: true`, SSE parser,
  plain-JSON fallback). `api.x.ai` / `us.api.x.ai` use the Responses API;
  every other host uses chat/completions. Cancellable from another thread
  by shutting the socket down, per-request receive timeout.
- `src/ai/engine.zig`: one background worker thread. The UI submits a job;
  a new keystroke cancels the running request. Streamed text comes back
  through a mutex-guarded buffer and a wake pipe in the event loop's
  `poll`, so the UI thread never waits on the network.
- `src/ai/context.zig`: prompt building (with redaction) and reply parsing
  (strips numbering, bullets, `$ ` and backticks; keeps only lines that
  extend what you typed; no control characters).
- `src/ai/ask.zig`: the output region (selection, last OSC 133 command, or
  the visible screen), the tail window, redaction, and parsing `REFS:`
  line/substring citations into search highlights.
- `src/app/ask_ui.zig`: the question bar and jump-between-matches.
- `src/app/ai_controller.zig`: debounce, ghost text, explain overlay,
  Ask the Output, status badge.
- `src/terminal/shell_integration.zig`: OSC 133 tracking (input, command
  history with exit codes and output tails).
- Tests run against `src/ai/mock_server.zig`, a scripted local HTTP server
  (streaming, plain JSON, HTTP errors, refused connections, hangs/timeouts,
  cancellation, auth header).

## Limits

- Small local models give rough suggestions; a bigger model
  (`qwen2.5-coder:1.5b`/`7b`, or a hosted one) is noticeably better.
- `ai.timeout_ms` covers the whole request, including name resolution and
  `connect()` (`src/net/dial.zig`), so an unroutable endpoint gives up on
  time and shows "AI offline". Requests to `api.x.ai` and `us.api.x.ai`
  wait at least 15s so grok-4.7 can finish its reasoning trace.
- In an SSH window (`--ssh`) the context says the session is remote
  ("over SSH to user@host") and leaves out the local OS and shell; the
  usual redaction applies. Without OSC 133 on the remote shell, the prompt
  is found heuristically (see [SSH.md](SSH.md#ai)).
- Ghost text is single-line and drawn up to the end of the cursor row.
- Each request opens a fresh connection (no keep-alive).
