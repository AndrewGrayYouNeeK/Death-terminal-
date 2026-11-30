# Performance

How YouNeeK Death Terminal schedules work, the knobs you can set, and measured numbers.
Run `zig build bench` (always ReleaseFast) to reproduce the micro-benchmarks;
`zig build bench -- frames` skips the slow parser section.

## How a frame is produced

1. **Sleep.** The GUI loop blocks in `poll()` on the PTY and the window
   connection. With nothing pending the timeout is infinite, so an idle
   terminal makes no wakeups and uses no CPU (there are no timers: the cursor
   does not blink).
2. **Coalesced PTY reads.** When the PTY is readable the loop reads 64 KiB at
   a time and parses until the PTY is empty, `read_budget_kb` (default 1 MiB)
   has been parsed, or about 8 ms have passed. Then it handles window events
   (keys, mouse, resize) before parsing more. With `cat bigfile` or `yes`
   running, input is never more than one batch behind.
3. **Pacing.** A redraw happens at most every `1/max_fps` s (default 120)
   while output streams, and only if something changed. Expose and resize
   force a redraw.
4. **Damage tracking.** `Frame.build` keeps the quads of every row and
   re-shapes only rows whose cells, highlight marks (selection/search) or
   block cursor changed. Frame-wide state (grid size, cell size, glyph-atlas
   epoch, reverse video, selection colours) triggers a full rebuild. The
   non-block cursor and the scrollbar are a tiny overlay that is always
   rebuilt. If nothing changed, nothing is drawn.
5. **GPU upload and draw.** Each cell quad is a 32-byte instance
   (pixel position/size as f32, atlas texel rect as u16, RGBA8 colour, kind);
   the viewport and atlas scales are push constants. A CPU mirror is updated
   only in the damaged ranges, and each frame-in-flight slot's persistently
   mapped instance buffer receives only the ranges it hasn't seen yet. Glyph
   atlas changes (dirty rectangle, or everything after a reset) are copied
   through a per-slot staging buffer, recorded in the frame's own command
   buffer. Everything is drawn with one instanced `vkCmdDrawIndexed`.
6. **Frames in flight.** Two frames can be queued. Each slot has its own
   command buffer, an image-available semaphore and an in-flight fence; each
   swapchain image has a render-finished semaphore. The CPU waits only when
   the GPU is two frames behind. The only full GPU waits are swapchain
   re-creation, instance-buffer growth and atlas-image growth. An out-of-date
   or suboptimal swapchain is re-created on the next frame.
7. **Software fallback.** Without a Vulkan text pipeline, the CPU rasteriser
   redraws only the pixel bands of dirty rows (and of the old/new overlay)
   and blits through Vulkan or XPutImage/SHM/GDI.

## Config keys

In config.lua these live under `render.` (`config.render.present_mode = "mailbox"`;
see [CONFIG.md](CONFIG.md)); the names below are the legacy config.txt keys.
They apply live on reload.

| Key | Default | |
|---|---|---|
| `present_mode` | `fifo` | `fifo` (vsync), `mailbox` (low-latency vsync, no tearing), `immediate` (no vsync, may tear), `fifo_relaxed`; `vsync` is an alias for `fifo`. If the surface doesn't support the mode: mailbox → immediate → fifo, immediate → mailbox → fifo. The chosen mode is logged at startup. |
| `vsync` | — | `true` = `fifo`, `false` = `mailbox` |
| `max_fps` | `120` | Upper bound on redraws per second while output streams; `0` = only the present mode limits it |
| `read_budget_kb` | `1024` | PTY bytes parsed per batch before input/drawing get a turn (16–65536); there is also a fixed ~8 ms time budget |

Set `DT_PERF_STATS=1` to print frames presented, unchanged frames skipped,
loop wakeups and PTY bytes/batches when the GUI exits.

Plugin timers (the bundled status-bar clock uses one) wake the loop only when
they are due. Until this was fixed, the time until the next timer was treated
as a timestamp, which gave poll() a 0 ms timeout. That made an idle window
spin at hundreds of thousands of loop wakeups per second (about 450 k/s on the
test VM). Now a 10 s idle measurement (strace -c) shows
10 `poll` calls, down from 152 594.

## Measurements

The machine is a cloud VM with Xvfb-style X11 (`DISPLAY=:2`) and **llvmpipe**
(Mesa software Vulkan). There is no real GPU, so GPU times are CPU times here.
"Before" is `feat/selection` (milestone 5) built with the same flags.

### In the GUI (ReleaseFast, 80×24, JetBrains Mono 11 pt)

| Test | Before | After |
|---|---:|---:|
| Idle CPU, 10 s with a prompt (`/proc/<pid>/stat` utime+stime) | 2 ticks (0.2 %), 16 ms poll wakeups | **0 ticks (0.0 %)**, `top` 0.0 % |
| `time cat` 22.9 MB `seq 1 3000000` (3 M short lines) | 18.4 s | **1.83 s** |
| `time cat` 29.7 MB base64 (76-column lines) | 24.3 s | **0.57 s** |
| `yes` running: Ctrl+C, type `touch /tmp/x`, Enter → file exists | 158 ms (155 ms is xdotool typing) | 126 ms (124 ms is xdotool typing) |
| `timeout 5 yes`: frames | — | 307 presented + 245 unchanged frames skipped (all-`y` screens look the same), 8 120 loop wakeups |

Raw PTY throughput on this VM (`script -qc "cat …" /dev/null > /dev/null`):
the seq file takes 1.89 s, the base64 file 0.45 s and `yes` gives 4.7 MB/s.
So `cat` now runs at the speed of the kernel PTY. Input latency under load was
already fine before (the old loop serviced the window after every 4 KiB read);
the change is that output no longer takes 10–40× longer than it should.

### `zig build bench` (120×50 grid, 10 k scrollback)

Parser/emulator throughput, 32 MiB per workload fed in 64 KiB chunks. Expect
±15 % run-to-run noise on this VM.

| Workload | Before MiB/s | After MiB/s |
|---|---:|---:|
| ASCII text (CRLF lines) | 10.6 | **105–131** |
| `yes` (`y\r\n`) | 0.5 | **7.9–8.8** |
| SGR colours | 21.2 | **50–53** |
| UTF-8 / CJK / emoji | 11.5 | **28.5** |
| Cursor movement (TUI-style) | 24.3 | **30–34** |

Where the gains come from: scrolling used to `memmove` the whole screen per
line. Now a row map is rotated and only the new row is cleared. Scrollback
stores lines without trailing blanks, printable-ASCII runs skip the
UTF-8/parser state machine, and CR/LF in the ground state run directly.

Frames (JetBrains Mono 11 pt, 5 300 instances on a 120×50 screen of
coloured text):

| Step | Before | After |
|---|---:|---:|
| Build, everything changed | 1.11 ms (every frame) | 1.24 ms |
| Build, 1 dirty row | 1.11 ms | **0.06 ms** |
| Build, nothing changed | 1.11 ms (and drawn) | **0.02 ms** (not drawn) |
| Instances uploaded for 1 dirty row | 5 300 × 64 B = 339 KB | **3 × 32 B = 96 B** |
| Pack all instances (full upload) | — | 0.007 ms |
| Software raster, full | 1.64 ms | 1.83 ms |
| Software raster, 1 dirty row (incl. build) | 1.64 ms + build | **0.12 ms** |
| Streaming: parse 1 MiB of `yes` + damage frame | — | 117 ms (8.5 MiB/s) |

### Resize and reflow

Resizing re-wraps soft-wrapped lines (screen and scrollback) at the new width.
It runs in two stages:

1. **During a window drag** each resize event re-wraps only the screen and
   the newest ~200 lines of history (`Terminal.resizeLive`, rounded to a
   logical-line boundary). Older history keeps its previous width for the
   moment (scrollback readers already accept rows of any width), and the view
   is at the bottom anyway after a resize. Every step starts again from the
   state before the drag, so nothing is lost or re-wrapped twice.
2. **120 ms after the last resize event** (`RESIZE_REFLOW_DEBOUNCE_MS`) the
   rest of the history is re-wrapped once (`Terminal.finishReflow`). The
   result is byte-identical to a single resize with the old algorithm (tested
   on mixed ASCII/CJK/emoji history with wrapped lines). Output that pushes
   lines into history, ED 3 or a non-drag resize (pane split) finishes or drops
   the pending reflow first; output that only redraws the screen (a prompt
   redraw after SIGWINCH) becomes the new starting point for later steps.

The reflow itself (`src/terminal/reflow.zig`) moves a history line that is a
whole logical line and still fits the new width instead of copying it (one
length compare after a short trailing-blank scan), recycles consumed row
buffers, sizes output rows to their content and re-wraps single-row lines
without a scratch copy. Release builds allocate scrollback rows with libc
malloc: rows over 64 cells are bigger than a page, which the
GeneralPurposeAllocator served with one mmap/munmap each, and that cost
several times more than the re-wrapping. Debug and test builds keep the GPA
for leak checks. The Vulkan side recreates the swapchain only when the size
really changed, and waits only on the in-flight frame fences (never
`vkDeviceWaitIdle`).

`zig build bench`, 10 k lines of ~105-column ASCII history, 120×50 → N×50,
a drag is one resize per column:

| Step | Before | After |
|---|---:|---:|
| Full reflow 120 → 80 columns | 172–187 ms | **17 ms** |
| Full reflow 80 → 120 columns | 64–79 ms | **5 ms** |
| Drag 120 → 80, per resize event: avg / worst | 93 / 174 ms | **1.0 / 6.5 ms** |
| Drag 80 → 120, per resize event: avg / worst | 66 / 94 ms | **0.5 / 0.9 ms** |
| After the drag 120 → 80: rest of history, once | — | 20 ms |
| After the drag 80 → 120: rest of history, once | — | 5.5 ms |

## Known limits

- Short-line floods: each screen row tracks how far it has been written
  (`hi_primary` / `hi_alt` in terminal.zig; cells past it are exactly blank).
  Newline, scroll and default-background erases clear only that used part,
  and a row pushed into scrollback is copied only up to it. Erases with a
  coloured background (BCE) still fill the whole row. `yes` went from
  8 MiB/s to ~38–40 MiB/s, `seq` from 22 to 72 MiB/s, and cursor-move TUI
  output from 36 to 55 MiB/s. The rest of a `yes` line is now per-line
  bookkeeping (parser, scrollback ring slot), not memory traffic.
- The deferred full reflow (17–20 ms for 10 k lines when narrowing) still runs
  in one go on the UI thread, once, 120 ms after a drag ends. It could be split
  across idle frames if larger scrollbacks make it noticeable.
- The whole swapchain image is redrawn each presented frame (the GPU only
  uploads damage). Partial presentation (`VK_KHR_incremental_present`) is not
  used.
- Bash/readline redraws its prompt on SIGWINCH using the old line width, so
  after a reflowing resize you can see a duplicated prompt or a lost row next to
  it. Other reflowing terminals behave the same without shell integration.
- Numbers come from llvmpipe; on a real GPU, the GPU side should be much
  cheaper.
