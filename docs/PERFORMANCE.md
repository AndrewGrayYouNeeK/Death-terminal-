# Performance

How YouNeeK Death Terminal schedules work, the knobs you can set, and measured numbers.
Run `zig build bench` (always ReleaseFast) to reproduce the micro-benchmarks;
`zig build bench -- frames` skips the slow parser section.

## How a frame is produced

1. **Sleep.** The GUI loop blocks in `poll()` on the window connection and
   one wake pipe shared by the PTY readers. With nothing pending the timeout
   is infinite, so an idle terminal makes no wakeups and uses no CPU (there
   are no timers: the cursor does not blink).
2. **PTY reader threads.** Every pane has its own thread
   (`src/app/pty_reader.zig`) that blocks in `poll()` on its PTY, reads 64 KiB
   at a time and parses into the pane's `Terminal`. All terminals of a window
   share one lock. The GUI holds it while it handles events, input, resize,
   selection and plugins and while it composes the frame, and releases it
   before rasterising and presenting (those work on the composed copy) and
   while it sleeps. A reader holds it only to parse: 16 KiB slices, at most
   2 ms or `read_budget_kb` per hold, and it lets go after the current slice
   as soon as the GUI asks for the lock. Readers never block on the mutex
   itself (they try-lock and sleep on a futex), so the GUI can stop and join
   a reader while it holds the lock (closing a pane). A reader wakes the GUI
   only when its pane goes from "nothing new" to "output pending"; if the
   next frame isn't due yet, the GUI goes back to sleep without taking the
   lock, so a flood costs about one GUI wakeup per frame. With `cat bigfile`
   or `yes` running, a key press waits at most for one 16 KiB slice.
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
   atlas changes (up to 32 dirty rectangles per atlas, or the whole image
   after it grows) are packed into one per-slot staging buffer and copied
   with one `vkCmdCopyBufferToImage` per atlas, recorded in the frame's own
   command buffer. Everything is drawn with one instanced `vkCmdDrawIndexed`.
   There are two atlases: a single-channel (R8) coverage atlas for text and
   an RGBA atlas for colour glyphs (emoji); see
   [Glyph atlas](#glyph-atlas-zoom-and-font-fallback).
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
| `read_budget_kb` | `1024` | Most PTY bytes a pane's reader thread parses per lock hold (16–65536); a hold also ends after 2 ms or as soon as the GUI wants the lock |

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

### PTY reader threads

Before: `main` at ce11d20 (PTY read and parsed on the GUI thread, 1 MiB /
8 ms per batch). After: reader threads. Both ReleaseFast, with the
frame-gap stats commit, on the same VM (Xvfb, llvmpipe, 80×24), runs
interleaved A/B, median of 3 (echo: 7 before / 6 after) with min–max.
The harness is in the PR description.

| Test | Before | After |
|---|---:|---:|
| `cat` 22.9 MB `seq 1 3000000`, MiB/s | 7.7 (7.3–8.6) | **11.7** (11.7–11.9) |
| `cat` 29.7 MB base64, MiB/s | 34.9 (32.3–37.7) | **58.9** (58.7–59.3) |
| `timeout 5 yes`, MiB/s | 4.2 (4.1–4.2) | **4.9** (4.8–5.8) |
| `yes`: GUI loop wakeups in 5 s | 10 731 (9 996–12 655) | **803** (773–811) |
| `yes`: frames composed per s | 82 | 79 |
| seq flood, frame gap p99 / max, ms | 21 / 23.6 | **19 / 19.1** |
| base64 flood, frame gap p99 / max, ms | 24 / 23.5 | **19 / 18.5** |
| Key echo during a 10 s flood (78-col lines), p50 / p90 / max, ms | 8.4 / 15.7 / 17.1 | **3.0 / 8.1 / 9.5** |
| Frame gap during that flood, p50 / p99 / max, ms | 23 / 40 / 48.4 | **17 / 27 / 34.8** |
| Key echo with no output, p50 / max, ms | 2.9 / 4.5 | 3.0 / 4.5 |
| Idle 10 s (`strace -c -f`), syscalls | 90 (90–110) | 90 (90–108) |
| Idle 10 s, CPU ticks | 0–1 | 0–1 |

The parser itself is unchanged: `zig build bench` gives `yes` 42.1 → 40.4
and `seq` 82.6 → 77.5 MiB/s on the same code (run-to-run noise).

Frame gaps are the times between drawn frames while output flowed
(`DT_PERF_STATS=1` prints them). Key echo is timed from `xdotool key` to the
byte arriving at a raw-mode program that is flooding the screen. The idle
syscalls are the 1 Hz status-bar clock (poll/read/recvmsg/mmap); the GUI
skips the futex wake when no reader waits, so the extra thread adds none.
The `yes` frame-gap max is higher after (87 vs 69 ms) only because
all-`y` screens are identical: about half the composed frames are skipped
as unchanged in both builds, and those don't count as drawn.

Thread safety: `zig build test` runs a stress test (a writer floods a pipe
with SGR/UTF-8/cursor output while a GUI-like thread snapshots the screen
under the lock; the final screen must equal a serial parse, and the GUI's
worst lock wait is reported: 4–5 ms), a stop-while-locked test and a real-PTY
test that resizes (`resizeLive` and full) during `seq 1 200000`.
`zig build test -Dtsan=true -Dtest-filter=reader` runs them under
ThreadSanitizer (clean).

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

### Glyph atlas, zoom and font fallback

**Atlases.** Text glyphs live in a single-channel (R8) coverage atlas;
colour glyphs (emoji) in a separate RGBA atlas that stores straight alpha
(sRGB-decoded by the sampler on sRGB swapchains, premultiplied in the
shader). Emoji are never tinted by the cell colour, and their edges are not
darkened by decoding premultiplied values. The text atlas is a quarter of the
old RGBA atlas's size for the same glyphs. Both grow 256/512 → 2048 px.

**Eviction instead of wiping.** Glyphs are packed on shelves grouped by
height bucket (glyphs between half and a full cell high share the cell
bucket). When an atlas can't grow any further, the least recently used glyph
is reused. The LRU lists are kept per (height bucket, 2 px width class), so
the head of a list always fits. Glyphs can't be evicted while they are:

- used by the frame being built (each lookup stamps the slot), or
- drawn by a row that `Frame` keeps cached (rows pin their glyphs and unpin
  them when they are rebuilt).

When a size has no free slot, a free slot of a taller bucket (up to 4×) is
borrowed. After that, a shelf whose glyphs are all free is handed to the
bucket. The whole atlas is only cleared if a single frame needs more glyphs
than fit, and that frame is then rebuilt. Each frame still makes one batched
upload: up to 32 dirty rects per atlas (when the list is full, the nearest
pair merges) in one staging buffer.

**Zoom.** Ctrl+= / Ctrl+- change the cell metrics at once (predicted from
the face's scalable metrics), so the grid and layout follow every step. The
cached glyphs are drawn scaled (nearest sampling) in the meantime: nothing is
rasterized, wiped or uploaded. 120 ms after the last step
(`Fonts.zoom_settle_ms`), the faces are re-sized in place with
`FT_Set_Char_Size` at the fractional pixel size (the 26.6 form of
`FT_Set_Pixel_Sizes`). Their `hb_font_t` objects are kept, and
`hb_ft_font_changed` re-reads the size and calls `hb_font_set_scale`. The old glyphs are
orphaned rather than wiped, and the next frame rasterizes only the visible
glyphs. DPI changes re-size immediately.

**Fallback fonts.** Fallback lookups are cached per Unicode block
(128 code points). A block's first fallback face is tried first for its
neighbours, so a CJK screen makes one system lookup instead of one per
character.

- **Linux:** fontconfig's `FcFontSort` result is cached per block (and per
  colour/text).
- **macOS and Windows:** there is no fontconfig. Font directories are indexed
  once on a background thread, started at font init. The index stores each
  face's charmap as code-point ranges. Lookups are in-memory binary
  searches; the old path opened every font file on each miss. Until the
  index is ready, a lookup returns "pending". The cell draws as a missing
  box, and the GUI polls (≤ 50 ms) and redraws when the index lands. Font
  files are never scanned on the main thread for a fallback.

`zig build bench -- atlas` (120×50, JetBrains Mono 11 pt, ReleaseFast).
"Before" is `main` at cd94084 with the same benchmark file:

| Test | Before | After |
|---|---:|---:|
| Scrolling CJK, 1 200 frames × 60 new glyphs: full atlas wipes | 5 | **0** |
| — atlas upload per frame, avg | 864 KiB | **27.5 KiB** |
| — worst upload, frames that don't grow the atlas | 15 969 KiB | **45 KiB** |
| — frames that grow the atlas image (one-off full upload) | 2 | 2 |
| — frame build avg / p99 | 1.62 / 2.74 ms | 1.54 / 2.40 ms |
| — worst frame (first CJK frame: loads the fallback face) | 44.5 ms | 27.7 ms |
| Zoom: 16 rapid steps, zoom + next frame, avg / worst | 2.46 / 3.01 ms | **2.10 / 2.60 ms** |
| — atlas upload per step | 1 024 KiB (wipe + re-upload) | **0** |
| — settle after the burst (re-size + re-rasterize visible) | — | 2.40 ms, 15.6 KiB |
| Fallback: 200 uncovered code points in one block, per lookup | 3.14 ms | **0.20 ms** |
| Fallback: 960 code points across 15 script blocks, per lookup | 96 µs | **35 µs** |
| Fallback: 2 000 CJK code points, block already resolved | 0.16 µs | 0.18 µs |
| First CJK / Devanagari frame (loads the face) | 4.4 / 3.3 ms | 4.7 / 3.6 ms |

Frame building is unchanged within noise in `zig build bench -- frames`
(full rebuild 1.13 → 1.10 ms, 1 dirty row 0.064 → 0.076 ms; this VM
varies ±15 %). The software rasteriser reads the 1-byte coverage atlas
directly with per-quad clipping: a full raster went from 1.75 to 1.35 ms.

The fallback numbers are from Linux (fontconfig). The macOS/Windows index
is covered by a test that compares it against FreeType on a font directory.
It has not been timed on those systems.

## Known limits

- The TUI/headless mode (`--headless` / `--tui`) still reads its PTY on its one thread.
- PTY reader threads were measured on Linux only. macOS (Cocoa's waiter
  thread polls the readers' wake pipe) and Windows (ConPTY output through a
  socket, wake via a socket pair) are compile-checked but not yet run on
  those systems.
- `yes` and `cat` throughput in the GUI is bound by the kernel PTY and the
  program writing, not the parser (`zig build bench` parses `yes` at
  ~38 MiB/s).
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
- During a zoom burst, glyphs are drawn scaled from the old size (slightly
  blocky for up to 120 ms). The cell metrics in that window are predicted
  from the face's scalable metrics; after the settle the grid keeps them.
- Atlas slots are rounded to 2 px widths and grouped by height, so some
  space is wasted next to short glyphs. Under extreme churn, a frame that
  needs more distinct glyphs than a 2048² atlas holds still falls back to a
  full clear.
