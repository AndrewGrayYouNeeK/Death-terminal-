# AI walkthrough

A popup that shows a new user how to use YouNeeK Death Terminal, and lets them ask the AI about it.

## When it opens

- **Once, on the first launch of the window.** When the sign-in gate is on, it waits until you are signed in (it never covers the sign-in screen). The check is made about every 2 seconds until a saved session exists.
- **From the command palette, any time:** open the palette and pick **AI Walkthrough — How to use Death Terminal**. The `ai_tour` action can also be bound in `config.keys` (it has no default chord, because the free function keys belong to programs in the terminal).
- It never opens in headless mode, and `DT_NO_TOUR=1` in the environment keeps it from opening by itself (the palette entry still works).

Closing it (Esc, **Skip**, or **Done**) writes `tour.txt` in the state folder, next to `ui.txt` (`$XDG_STATE_HOME/death-terminal`, default `~/.local/state/death-terminal`; `%LOCALAPPDATA%\death-terminal` on Windows). With that file present it does not open by itself again. Delete the file to see it on the next launch.

## The steps

1. Welcome & Basics: copy, paste, find, scrollback, zoom
2. Tabs & Panes: new tab, jump to a tab, split, move focus, zoom a pane
3. Built-in AI Assistant: ask about the output, explain the last error, accept ghost text
4. Command Palette & Themes: the palette, status bar, reloading config, theme names
5. SSH & Session Sharing: the SSH palette, `--ssh`, share / join / stop
6. Offline AI Setup: `--ai-setup`, `--doctor`, the AI badge
7. You're Ready: how to reopen the tour, Time Travel, what's new

Shortcuts are not typed into the text. They are read from the live key table, so a rebound key shows the key that works, and macOS shows Cmd / Option where Linux and Windows show Ctrl / Alt.

## Keys and mouse

| Input | Action |
|---|---|
| Left / Right, Tab / Shift+Tab | Back / Next |
| Home / End | First / last step |
| Enter | Next step; with text typed, ask the AI instead |
| 1, 2, 3 | Ask an example question (while the question box is empty) |
| Type, Backspace, Ctrl+U, paste | Edit the question |
| Up / Down, PgUp / PgDn, wheel | Scroll a long answer |
| Esc | Close |
| Click | **Back**, **Next** / **Done**, **Skip**, a step dot, an example question |

The popup is modal: nothing you type reaches the shell while it is open.

## Ask the AI

A question goes through the normal AI order: the configured endpoint (Grok when set up), then the built-in model, then Ollama. It is sent with a short system prompt that lists Death Terminal's real features and this computer's shortcuts, with the question redacted like any other request. The answer streams into the popup and its first line says who is answering (`AI: built-in`).

Meanwhile (and whenever no AI can answer: the built-in model is still downloading, `config.ai.enabled = false`, nothing reachable) the popup shows an instant **guide answer** built from the same step texts, with the shortcuts that fit the question first. So it is useful the moment the app opens. While the built-in model downloads, the first line says so; ask again when it finishes. Nothing from the popup is sent anywhere until you ask a question.
