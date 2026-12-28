# Debugging and testing

## Looking into a running wmaker-wl

| Tool | How | What you get |
|---|---|---|
| Log filter | `WMAKER_LOG=info,anim=debug` or `--log` | filtered log lines on stderr |
| Invariant check | `WMAKER_CHECKS=1` | after every manage sequence the model invariants (`src/invariants.zig`) are checked; violations are logged as `err(check)` |
| Flight recorder | always on (info and up); `WMAKER_TRACE=1` adds `debug` | the last 256 log lines, in memory, independent of the filter |
| State dump | `pkill -USR1 wmaker-wl` | `$XDG_RUNTIME_DIR/wmaker-wl-state.txt` (else `/tmp`): outputs, monitors, workspaces, columns, windows, seats, rules, invariants, perf table, recent log lines |
| Crash dump | automatic, on a Zig panic | the message (`wmaker-wl: crash: ...`), then the same state dump as above, then the stack trace, on stderr (`session.log`, the journal) |
| Perf probes | in the dump | for `manage`, `layout`, `render`, `checks`, `monitors`, per window `configure` and `place`, and the scene parts `dock_ui`, `mini_ui`, `menu_ui`: count, mean, p50/p95/p99, max |
| Stutter warning | automatic | a manage sequence over 8 ms is logged as `warn(perf)`, at most once a second, with the part that took most of it and the slowest window |

`WMAKER_LOG` takes a list of rules separated by commas or blanks. A bare level sets the default for all
scopes, `SCOPE=LEVEL` overrides it for one scope (the last rule for a scope wins). Levels are `off`,
`err`, `warn`, `info`, `debug`. The default is `info`. Every source file logs under its own scope, so a
line reads `info(window): ...`. The scopes are `action`, `anim`, `check`, `compat`, `config`, `dock`,
`dockapp`, `dockhost`, `dump`, `files`, `keyboard`, `boot`, `main`, `output`, `perf`, `process`, `seat`, `sequence`,
`server`, `svg`, `ui` and `window`.

The invariant check costs O(windows) per sequence. It is for hunting a bug, not for leaving on. "invariants:
all hold" in the dump is the quickest answer to "is the model broken or only the picture?".

`wmaker-wl --check` reads the config, key bindings, root menu, window attributes and `WMState` the way a
session would, reports what is wrong, and exits with 0 or 1 without starting anything.

## The keyboard does nothing

Start with `wmaker-wl --log info,keyboard=debug` from a TTY (stderr to a file: `... 2> ~/wl.log`), press a
key, and read the log:

| Log line | Meaning |
|---|---|
| `config ...: N binds` at start | config.lua was read and its binds turned into commands. `0 binds` means the config is empty or broken: run `wmaker-wl --check` |
| `keyboard ...: N layout(s), repeat R/s after D ms, B binds` | a keyboard was found and set up. Without this line libinput gave no keyboard (check the seat: `loginctl seat-status`, group `input`, `seatd`) |
| `err(keyboard): B binds in the config but C commands` | the model was not loaded at start: a bug, not a config problem |
| `warn(keyboard): the keymap from XKB_DEFAULT_* does not compile` | typo in `XKB_DEFAULT_LAYOUT` & co (`environment` in config.lua, or `~/.config/wmaker-wl/env`); the keyboard runs with `us` meanwhile |
| `debug(keyboard): key K mods M: bind I ...` / `no bind, goes to the client` | what a key press did. `M` is the modifier mask (Super is `0x40`, Shift `0x1`, Ctrl `0x4`, Alt `0x8`) |
| `info(keyboard): switching to vt N` | `Ctrl+Alt+F<N>` was pressed; this works whatever the config says |

`wmaker-wl --binds` lists what is bound. `Super+Shift+e` leaves the session, `Ctrl+Alt+F<N>` switches to another
terminal if everything else fails.

## Tests

```
zig build test            # all unit tests: compositor (model, config, monitors, diagnostics) and wlprefs
zig build test-wlprefs    # only wlprefs
zig build test-examples   # only the examples (wl-battery, wl-clock; separate projects)
zig build test-all        # test + test-examples
zig build bench -Doptimize=ReleaseFast                 # benchmark
zig build bench -Doptimize=ReleaseFast -- --check      # with budgets, exit code 1 when exceeded
zig build bench -- --quick | --csv
```

- `src/model_test.zig`: operations on the data model (fixture with dummy Wayland objects).
- `src/diag_test.zig`: the invariant checker (on good models and on deliberately broken ones), the dump,
  monitor rules, windows returning, output order, and a randomized test: 24 seeds × 150 random operations
  (place, float, fullscreen, minimize, move, monitor on/off, monitor gone and back), with
  `invariants.check` after every step. A failure prints the seed and step, so it can be reproduced.
- `src/fuzz_test.zig`: feeds garbage to everything that reads a file or string (property lists, XPM,
  `config.lua`, key-binding commands). It only checks that nothing crashes, hangs or leaks.
- `src/monitors.zig`, `src/perf.zig`, `src/trace.zig`: tests inside the files.
- `src/config.zig`: among others `monitor()` and `monitor_profile()`: tables, typos, wrong values.
- `src/action.zig`: the argument parsers (`workspace`, `set_column_width`, `float_move`, ...), workspace
  stepping, width presets.
- `src/output.zig`: `sanitize` (a work area almost fully taken by a bar is discarded).
- `src/lua.zig`: memory limit of the Lua states, type strictness of the readers, tables, `load` / `call`.

**Adding a file with `test` blocks?** Add one line to the `test { }` block of `src/root.zig`:

```zig
_ = @import("name.zig");
```

That is all. A file that is not listed there never runs its tests, and neither does a
`pub const x = @import(...)` somewhere else. For wlprefs the list is `wlprefs/src/root.zig` (same line,
separate module), for the examples it is their `main.zig`. `zig build test` runs the compositor and wlprefs
lists together. Nothing checks for a forgotten entry, so after adding tests it is worth seeing the new
test names appear once in the output.

## Benchmark (`src/bench.zig`)

`zig build bench -Doptimize=ReleaseSafe` (or `ReleaseFast`; a Debug run is only printed, never checked).

**Scope.** This is a *model* benchmark: synthetic models with 1, 10, 50, 100, 500 and 1000 windows, no
compositor, no clients, no rendering. It times `layout.compute` (columns and stacks, with and without
`follow`, and the same windows spread over four outputs), placing all windows, moving all of them to
another workspace, the invariant check, `motion.visualState` for every window (all moving, all at rest),
monitor order and primary with 16 monitors, and rule and profile lookup. It says "the model is not the problem" or "the model became quadratic". It says nothing about frame
times, missed deadlines or what real clients cost; for those see the probes above (`perf`, `SIGUSR1`).

**How a number is made.**

- Each case is warmed up (untimed; `--warmup N`, default a tenth of the repetitions, 3 to 100) and then
  timed call by call. Calls shorter than 2 µs are timed in batches (the `batch` field in `--json`/`--csv`)
  so that the clock read does not dominate. The cost of a clock read is measured and printed. A case whose
  median is within ten clock reads and that was not batched is marked `*`: take it as an upper bound.
- At least 1000 timed repetitions for the cheap cases; placing and moving every window take fewer with
  500 and 1000 windows (300 and 100), because one repetition takes milliseconds. `--quick` divides by ten.
- The whole set is run `--repeat N` times (default 3, `--quick` 1). The table pools all samples; `spread%`
  is how far apart the per-run means were. A large spread means a noisy machine.
- p50, p95 and p99 are exact (nearest rank over all samples, not a histogram) and are only printed when
  there are enough samples: 10, 20 and 100. Otherwise `-`. The maximum is always printed; `!` marks a maximum
  over ten times the p99, which is one bad sample (a page fault, the scheduler), not the cost to expect.
- `allocs` and `bytes` are what one call allocates, counted by an allocator under the model. A hot path that
  starts allocating shows up there before it shows up in time. (Today `move all windows` and `place all windows`
  allocate once per window; layout, the invariant check and the monitor lookups do not allocate.)

**Machine readable and regressions.**

```sh
zig build bench -Doptimize=ReleaseSafe -- --json --out dump/base.json    # dump/ is in .gitignore
# ... change something ...
zig build bench -Doptimize=ReleaseSafe -- --baseline dump/base.json      # exit 1 on a regression
```

`--baseline FILE` compares the means with an earlier `--json` result and fails when a case is more than
`--threshold PCT` percent slower (default 50) *and* more than a microsecond slower. Compare runs from the
same machine and build mode; absolute numbers from different hardware mean little. `--csv` prints the same
table as CSV. The header of a run (and `meta` in the JSON) records build mode, Zig version, OS, architecture
and CPU, so a result can say where it was measured.

The budgets in `--check` are deliberately loose (roughly ten times what a current laptop needs). They are
meant to catch "layout became quadratic", not a bad day, and they only apply to optimized builds.

Reference, ReleaseSafe on one 2025 server core, 1000 windows: layout about 20 µs, the invariant check about
16 µs, moving all windows about 30 µs (one allocation per window). The model scales roughly linearly,
so stutter is more likely to come from clients, rendering or the config than from the model. These numbers are
from a container, not from fixed reference hardware, and I have not measured with real clients yet.

## Graphics and backend variables

wmaker-wl lets wlroots pick the backend, the GPU and the renderer. When that goes wrong (black screen,
no outputs, the wrong GPU), these wlroots variables say what to use instead. Set them in the shell
before `wmaker-wl`, or as `export NAME=value` in `~/.config/wmaker-wl/env` (read by `wmaker-wl-session`):

| variable | what it does |
|---|---|
| `WLR_BACKENDS` | comma-separated backends to try: `drm`, `libinput`, `wayland`, `x11`, `headless` |
| `WLR_DRM_DEVICES` | colon-separated list of DRM devices (`/dev/dri/card1:/dev/dri/card0`); the first one is the primary GPU that renders |
| `WLR_RENDERER` | `gles2`, `vulkan` or `pixman` |
| `WLR_RENDERER_ALLOW_SOFTWARE=1` | allow a software renderer when no GPU one works |
| `WLR_NO_HARDWARE_CURSORS=1` | draw the pointer in the scene, not on a hardware plane (a flickering or missing pointer) |
| `WLR_LIBINPUT_NO_DEVICES=1` | start without input devices (no error when there are none) |

wlroots' own messages (backend, GPU, renderer chosen) go to stderr at `info` level, the same place as the log of wmaker-wl.

## A test that hangs

`zig build test --test-timeout 60s` stops a test that runs longer than that and names it, instead of
leaving the build frozen. `zig build test -Dtest-filter=<text>` runs only the tests whose name contains the
text (to look at one test alone).
