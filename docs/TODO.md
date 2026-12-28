# TODO

- [x] **Window layout and title bars.** `window_layout = "classic"` (every window floats, Window Maker's
      placement in `placement.zig`, `window_placement`) or `"scrolling"` (the strip); the default config has `classic`.
      Title bar, miniaturize and close buttons and resize bar are a port of Window Maker's `framewin.c` (new style;
      `titlebar.zig`, `framegeom.zig`, `titlebar_scene.zig`), switched by `titlebar`, with `NoTitlebar` and
      `NoResizebar` working. Tested on the model (`framegeom.zig`, `placement.zig`, `manage.zig`); the drawing and the
      mouse handling (`titlebar_scene.zig`, `cursor.zig`) are **not compiled or run yet**, expect small fixes.
      Still open:
  - [x] **wlprefs pages** for all of these (Window Handling, Appearance and Fonts have tabs now, see
        [WMPREFS.md](WMPREFS.md)), and the layout of a key binding in Keyboard Shortcuts ("Active in"); the tabs and the
        new widgets are not compiled or looked at yet (`wlprefs --shot DIR` draws every tab).
  - [x] **Window menu** (right click on a title bar), **maximize** variants of a floating window, **shade**: see
        [TITLEBAR.md](TITLEBAR.md); not compiled yet either. Still missing from Window Maker's menu: Resize/Move,
        Select, Attributes..., Launch. (Kill and Keep on top / at bottom are there; not run with real windows yet.)
  - [x] Snap to the screen edge (`window_snapping`, `snap_top_maximizes`, `snap.zig`); not run with a real pointer.
  - [x] `DragMaximizedWindow`, half-maximized windows moving between screens, `AlternativeHalfMaximized`, "Central" and
        "Tiled" (MAXIMUS) of "Other maximization" (see [TITLEBAR.md](TITLEBAR.md)); not compiled or run yet.
  - [ ] Title bar styles `old` and `next` (`TitleBarStyle`), gradient / pixmap textures, themes for the title colours,
        title bar for DockApps never (as in Window Maker).
  - [x] `window_placement = "manual"` (click the place, `placing.zig`); not compiled or run yet.
  - [x] Right / middle click on a title bar (window menu, window list), mouse wheel on it (up shades, down
        unshades); not compiled or run yet.
  - [ ] Pushed-button look and the `PTitleBack` ("persistent focus") state need a look with real windows.
- [x] **Docks: space and overlap.** Pinned down with exhaustive model tests (every side, corner, `dock_offset`, screen
      size, and a Dock that changes side between two layouts, as on a reload), then fixed. One output only: the Dock and
      its reserved column exist on the primary output (other outputs reserve nothing, tested). *Windows never
      overlap the Dock*: tiled windows shown under its column (also scrolled partly under it, also with layer-shell bars
      on any edge) is tested and does not happen. What overlapped were **tiles**, when the Dock and the Clip were on the
      same side (`dock_edge = "left"` with the default `clip_corner = "top_left"`, or right and `top_right`): (1) the
      Dock's logo (with `dock_offset = 0`) or a Drawer pushed to the bottom row lay on the Clip's corner tile, (2) the
      Clip's tiles, which run down the screen edge from the corner, lay on the Dock's tiles, (3) with a full Clip or a
      small screen the Clip's row along the top reached the Dock's column on the far side. A fourth fault came up
      beside it: Clip tiles without a saved place were placed for a 1920 x 1080 screen and the top left corner, and
      the first layout only adopted the real corner, so with another corner or a smaller screen they lay off the screen.
      Now: no Clip tile in the Dock's column on either side, the Dock's rows stay clear of the Clip's corner tile,
      tiles without a saved place are placed at the first layout (see docs/DOCK.md, "Who has which room").
- [ ] **Dock and Clip on every output**, or selectable per output. For now they are on the primary monitor
      (`monitor(..., { primary = true })`).
- [ ] **Several seats.** Menu and Dock belong to the first bound `wl_seat`; other seats get no pointer and
      no keyboard for the menu.
- [x] **Drag-reordering of columns.** `tiled_drag = "reorder"` (default `"float"`, the old behaviour): dragging a tiled window with
      `mouse_mod`+left button moves it between columns or into a column, live (`workspace.dropTarget`, `dropWindow`;
      model tests only, not run with a real pointer). Over another output the window moves to the workspace shown
      there and is placed in that strip on the next pass (`types.outputAt`, `pointer_op.reorder`; model tested).
      Still open: dropping onto another workspace of the same output, and a marker that shows where it will land.
- [ ] **Save session** (`SAVE_SESSION`: windows, workspaces, columns). Only worthwhile if programs can be
      recognised and started again, which needs an `app_id` to start-command mapping first. The Dock
      entries already have the pieces for that.
- [ ] **`wmaker-wl --restart` / `RESTART` menu entry.** Re-executing the process would drop the existing
      compositor, which would end the session. `SIGHUP` reload
      (`pkill -HUP wmaker-wl`) covers the main need, new config without restarting the session.
- [ ] **Dock menus: *Keep Application*, *Rename Workspace*, Info Panel.** The rest of the tile menus is done
      (`dock_menu.zig`; model tested, not run with a real pointer).
- [ ] **Window menus** (the root menu and the window list are done): the title bars exist now, see the sub-list of "Window layout and title bars" above.

- [x] Detect mirrored monitors and treat them as one (`outputs.updateMirrors`, `Output.mirror`, see [MONITORS.md](MONITORS.md);
      tested on the model only). Panels on the mirror now take room on the leading monitor too (not compiled or run yet).
- [ ] `wlr-output-management` (kanshi, wlr-randr). Done without it: `monitor()` rules set `mode`, `scale`, `x`/`y` and on/off directly (`output.zig`, not run). Still to do: the protocol, instead of only running
      an external command (kanshi, wlr-randr) from `monitor_profile`.
- [ ] Test hotplug against real plugging and unplugging. The model side is tested
      (debouncing, rules, windows returning). What needs checking is the order of the wlroots events.

- [ ] Measure Manage + Render p50/p99 with real clients, at 1, 10, and 50 windows, with and without animations. Current benchmarks only cover model-level performance in Debug builds.
- [x] Add per-window probes for `applyManage` / `applyRender` and probes for `Ui.sync`, so 8 ms warnings can be traced to their source.
      Probes `configure`, `place`, `layout`, and `dock_ui` / `mini_ui` / `menu_ui` (the former `Ui.sync`); the warning
      names the biggest part and the slowest window. Not compiled or run yet.
- [x] Benchmark all configurations in `ReleaseFast` and `ReleaseSafe`. Debug timings are not representative of real-world frame performance.
      Both modes run the whole model benchmark (`zig build bench -Doptimize=ReleaseSafe|ReleaseFast`); the comparison
      is under "Compare build configurations".
- [x] Make `Ui.sync` redraw only changed content. Checked all three: nothing is redrawn on a pass that changes nothing.
      Dock and Clip cache the drawn tile per look (`Scene.bufferFor`; an unchanged tile only gets position and size);
      the menu has a `dirty` flag per level (`MenuUi.sync` draws only dirty or newly shown ones, `Menu.clean` resets
      them); the miniaturize outline remembers the frame it shows (`MiniUi.shown`) and draws only a new one.
- [x] Optimize the animation path so only changed windows receive requests. Already the case: `applyManage` sends a size
      only when it changed (`sent_w`/`sent_h`), `View.place` skips what is unchanged (`view.last`), and there is no
      16 ms timer to drift: an animation is paced by the monitor (one pass per displayed frame, `Monitor.onFrame`) and
      costs nothing when it ends. A test in `manage.zig` now pins it: a camera move sends no configure at all.
- [ ] Reduce idle costs to zero. When nothing is happening, `poll` should sleep without a timeout. Count wakeups per second with `strace -c` or `perf`.
      *Done: the monitor-settle, DockApp-hold and Dock timers are now switched off when nothing is pending any more
      (before, an armed one still fired once for nothing); animations need no timer (see above); key repeat and the
      blank timer run only while needed.* Still open: the `strace -c` count in a real session.
- [ ] Eliminate file I/O from the Manage/Render paths. Dock icons are now loaded at most 3 per pass (`dock_scene.zig`, `icons_per_pass`): the other tiles show without a picture for a few turns of the loop and get it in the next passes, so a Dock with many apps no longer holds the first pass; the first load of each icon still reads files inside a pass. Still open: SVG loading, `WMState` writes, the menu. Icon searches (themes and `.desktop` files), SVG loading, and `WMState` writes must never block a sequence. Cache results or defer work until outside the frame path.
- [x] Investigate benchmark outliers. The 2721 µs / 360 µs maxima came from the first, cold calls: since `measure` runs
      untimed warm-up calls first they are gone (checked-in log: `layout columns` 100 windows max 3.1 µs, p99 1.8 µs;
      a ReleaseFast run in a container: max 9 µs). Not the allocator: the `allocs` column shows 0 allocations for every
      layout, animation and invariants case. What is left is a single `!` maximum now and then (scheduler, page fault),
      which the table already marks.
- [ ] Run long-duration memory soak tests. Open and close windows, connect and disconnect monitors, and reload with `SIGHUP` for several hours while monitoring RSS. Check for leaks with Valgrind or the debug allocator.

- [ ] Count allocations in hot paths. *Done: the benchmark counts them (`allocs`, `bytes` per call, `Counting` in
      `bench.zig`): layout, animation, invariants and log allocate nothing; placing and moving allocate one column
      (64 bytes) per window.* Still open: Manage and Render (not in the model benchmark), and whether the column
      allocations should come from a pool.
- [x] Cache Cairo/Pango resources. Reuse text measurements, layouts, and font maps instead of rebuilding them on every draw. Rebuild menu rows only when their contents change.
      Already cached: parsed font descriptions, one layout for drawing and one for measuring (`wm_text.c`), measured
      sizes in a hash table (`gfx.measureText`), menu levels only when dirty (see `Ui.sync`). One flaw found by the new
      bench cases `text: ...`: the font cache had 4 slots but the config uses five faces, and with first-in-first-out
      replacement five faces in turn never hit, so every string parsed its description again (+8 %: 111 vs. 103 µs
      per 16 strings). Now 8 slots. Numbers (ReleaseFast, container): drawing a short string ≈ 6.4 µs, measuring a
      known one 20 ns, a new one ≈ 5.2 µs.
- [x] Measure logging overhead. A filtered message is never formatted: `logFn` checks the filter before
      `defaultLog`, and the flight recorder skips `debug` unless `WMAKER_TRACE=1`. A `debug` message that no rule
      allows is now dropped by one compare (`Filter.max`), without the scope lookup; a level every scope allows passes
      without it too (`Filter.min`). Bench cases `log: ...` (ReleaseFast, container): dropped `debug` < 1 ns, scope
      lookup through 16 rules ≈ 10 ns, flight recorder formatting an `info` line ≈ 20 ns. Printing to stderr is the
      terminal's or the journal's cost and is not timed.
- [x] Benchmark multiple monitors: test 3–4 outputs with animations and rapid hotplug sequences, including repeated connect/disconnect cycles within a second.
      Bench cases `hotplug: unplug + replug` and `hotplug: 5 flaps in 1 s` (four outputs, animations on, through the
      real `manage.run`; the bench checks that the windows of the output leave and come back). ReleaseFast, container,
      50 / 200 windows: 12 / 36 µs per unplug + replug (both passes), 32 / 134 µs for five flaps in under a second,
      about two allocations per moved window. Together with `layout 4 outputs` and `animation 4 outputs` the model
      side is covered; the order of the wlroots events (above) is not.
- [ ] Stress-test many clients. Open and close 100–200 terminals simultaneously. Measure time to first frame, frame time, and `move all windows`. The Debug benchmark currently shows around 10 ms for the latter with 1000 windows.
- [ ] Measure startup time until the WM is ready, including Lua configuration, icon directories, `WMState`, and autostart. Introduce lazy loading if necessary.
      *Done: the Lua part, bench cases `config: built-in` (≈ 0.24 ms, ReleaseFast, container) and `config: built-in +
      user file` (≈ 0.35 ms with ~40 options, rules and binds). Not worth lazy loading.* Still open: icon directories,
      `WMState`, autostart, and the time to the first frame.
- [ ] Measure input latency from key press to the committed frame. The path runs through the queue, `manageDirty`, and one pass.
- [x] Measure configuration reload latency from `SIGHUP` to completion using large configurations with many includes. Reloading must not block a frame.
      Bench cases `reload: ...` run `manage.reload` (the reload, which the pass does between two frames) with real
      files in a temporary directory and 200 windows on four outputs: config.lua with its includes, RootMenu,
      WMWindowAttributes, commands, monitor rules. ReleaseFast, container, warm page cache, p50 / p99:
      no files 0.42 / 0.54 ms, 20 includes + 200 binds + 100 menu entries + 50 rules 0.70 / 0.78 ms, 200 includes +
      900 binds + 500 menu entries + 300 rules 2.2 / 2.3 ms (ReleaseSafe 2.7 / 3.1 ms). That is about 8 µs per include
      and fits in one frame at 120 Hz (8.3 ms), which the budget of the largest case now enforces (`bench --check`).
      The signal itself adds no wait: `SIGHUP` sets `reload_pending` and starts a pass. What the compositor does
      around the reload (keymap, libinput, Dock tiles and their icons, redraw) is not in the model; it is part of
      "Benchmark the real compositor".
- [x] Investigate `process.spawn` overhead with large address spaces. `process.zig` already uses `posix_spawnp` (glibc
      clones with `CLONE_VM`, no page tables are copied). Measured with a parent holding 0 / 512 / 2048 MB:
      `posix_spawn` 0.68 / 0.65 / 0.64 ms, `fork`+`exec` 0.87 / 4.4 / 29 ms. Nothing to change.

- [x] Add benchmarks with animations and multiple outputs to `src/bench.zig` (`animation 4 outputs: moving`,
      `layout 4 outputs, follow`, besides the one-output animation cases). Hotplug is a compositor event and stays
      with the multi-monitor item above.
- [ ] Run `bench -- --check` in CI against a stored baseline (CI runs the budgets; `--json` / `--baseline` exist, but a baseline from a hosted runner means little) to catch regressions. Current performance budgets are intentionally loose.
- [ ] Document reference numbers for fixed, real hardware rather than a container.
- [ ] Compare build configurations: `ReleaseSafe` vs. `ReleaseFast`, stripping, and LTO. If the performance difference is small, recommend `ReleaseSafe`.
      *Done for Safe vs. Fast (the whole model benchmark, container, 67 cases): median p50 ratio Safe / Fast 1.05;
      the worst cases ≈ 1.3 × (`place all windows`, 1000 windows: 15 µs vs. 20 µs; `config: built-in + user file`
      0.35 ms vs. 0.44 ms), only `outputs: order+primary` more (0.28 µs vs. 1.0 µs). Recommendation: `ReleaseSafe`,
      which is already the default.* Still open: stripping and LTO (binary size), and the same on real hardware.

- [ ] **Try the session for real**: from GDM, SDDM, greetd and ly, and from a TTY. With and without
      systemd (`WMAKER_NO_SYSTEMD=1`), with elogind and seatd. Check that `graphical-session.target`
      comes up, that `READY=1` arrives, and that `wmaker-wl-shutdown.target` stops what it should.
- [x] A **crash** ends the whole session. `wmaker-wl-session` logs the exit status (and the last journal lines under
      systemd) and prints a message on the terminal; a Zig panic now also prints the state dump (with the last 80
      log lines) to stderr, i.e. into `session.log` or the journal, before the stack trace (`diag.crashPanic`;
      not run). A crash inside wlroots or libc (SIGSEGV, `abort`) still leaves no dump.
- [ ] **Packages**: `flake.nix` and `manifest.scm` are development shells only. Add a Nix package
      and NixOS module (`services.displayManager.sessionPackages`), a Guix package

- [x] `ext-session-lock` (screen locker, `lock.zig`), idle notify and inhibit, `xdg-activation` (`protocols.zig`); in the
      code, not run.
- [ ] Screen capture (`ext-image-copy-capture`, screencopy) for `grim` and screen sharing, and the
      matching portal; until then `wmaker-wl-portals.conf` only knows the GTK backend
- [ ] `wlr-output-management`, `wlr-foreign-toplevel-management`, gamma control (pointer constraints and relative pointer are in `cursor.zig`, not run)
- [ ] Touch, tablet, switches (only keyboard and pointer are used)
- [ ] XWayland (decide whether at all)
- [ ] Notifications, a wallpaper, a screenshot key and a lock key in the default config, once the
      protocols above exist
- [ ] Tests of the example DockApps run only with `test-all`.

- [x] **Profile expensive operations.** Investigated outliers in `invariants`, `outputs: order+primary`, and
      `monitors: rules+profile`. Noise, not bottlenecks: over six runs the `!` maxima moved between 7 and 14 different
      cases per run, trivial ones included (`log: debug dropped`, 0.01 µs), and the p99 of the three stays within 2 to
      3 × the p50. They allocate nothing and scale linearly: `invariants` ≈ 12.7 ns per window (1000 windows: 12.7 µs,
      0.15 % of a 120 Hz frame), `outputs: order+primary` 0.29 µs for 16 outputs, `monitors: rules+profile` 2.4 µs for 8.
- [ ] **Benchmark the real compositor.** Measure manage and render paths with real Wayland clients at 1, 10, 50, and 100 windows, including p50/p95/p99 and maximum latency.
- [ ] **Measure end-to-end frame performance.** Track frame times and missed frame deadlines separately from internal model-operation timings.

- [ ] **Remove `protocol/`**: fetch `wlr-protocols` as a pinned dependency instead of keeping a copy of its XML. Details:
      section 8 of [TODO wlroots.md](TODO%20wlroots.md). *Done: the unused `scanner.generate` lines are pruned.*

- [ ] Better live config reload: `environment` changes (including `XKB_DEFAULT_*`) need a new session.
      *Done: a reload re-creates the keymap when a `keyboard_*` option changed.*
- [x] libinput: per-device settings with `pointer("name | vvvv:pppp | *", { type, enabled, tap_to_click, natural_scroll,
      disable_while_typing, accel_speed, accel_profile, click_method, left_handed })` in config.lua (`config.zig`
      `PointerRule`, `Config.pointerSettings`, applied in `libinput.zig`; not run). A config reload applies the
      settings to devices that are already there.
- [ ] independant drag & drop for every dockapp

