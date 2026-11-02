# Developer Notes

## Known API Caveats

- Primary target environment for current development: macOS 26.2 on M1 MacBook Pro.
- `DiskProvider` currently parses `/usr/sbin/iostat -d -K -c 2`.
- On this macOS flavor, iostat exposes combined throughput columns, not explicit read/write split.
- Standard temperature mode is `ProcessInfo.thermalState` (qualitative and coarse, not direct Celsius).
- Privileged temperature sampling executes in `PulseBarPrivilegedHelper`, not the app process.
- Helper source chain: IOHID temperature services -> AppleSMC fan probe -> `/usr/bin/powermetrics` fallback.
- App and helper communicate via local unix socket IPC (`/tmp/pulsebar-temp.sock` by default).
- Privileged helper launch is requested via macOS admin prompt (`osascript ... with administrator privileges`).
- Privileged helper launch writes PID/log diagnostics to `/tmp/pulsebar-helper.pid` and `/tmp/pulsebar_priv_helper.log`.
- Privileged temperature parser is best-effort and can drift with OS/hardware output changes.
- On some modern macOS builds, `powermetrics` may expose power/thermal-pressure only and no Celsius sensor values; IOHID remains the primary Celsius source.
- AppleSMC fan keys can vary by model; helper emits diagnostics and parity-blocked state when fan hardware is expected but RPM channels are missing.
- Launch-at-login via `SMAppService` can fail in unsigned/debug contexts.
- Notification delivery requires user authorization.

## Chart System Guardrails

- Full-size charts: build `PreparedTimeSeriesChartModel` via `ChartSeriesPipeline` factories only; render with `DashboardTimeSeriesChart` (do not add inline `Chart` / `AreaMark` / `LineMark` in tab or pane views).
- Mini charts: use `DashboardMiniChart` for overview sparklines, compact CPU history, and menu bar graphs (no ad-hoc time-series `Path` elsewhere).
- Detached panes: `DetachedMetricsPaneShell` + `DetachedPaneLayout.contentHeight(for:)`; panel height must not track parent window height.
- Default chart area opacity: `0.32` (profile backfill uses the same value for legacy installs missing the field).
- Chart sample budgets (`ChartSampleBudget`) are separate from mini-chart presentation (`DashboardMiniChartPresentation`).
- Detached pane reload deferral lives in `DetachedPaneHistoryRefresh`; panel height uses `DetachedPaneShellMetrics` sums that mirror `DetachedMetricsPaneShell`.
- Chart data prep: `ChartSeriesPipeline.swift`; chart types/overlays: `TimeSeriesChartSupport.swift`; hover/legend helpers: `ChartInteractionSupport.swift`; plot paths: `ChartPlotGeometry.swift`.
- Detached pane models: `PreparedTimeSeriesChartModel.fromCPU` / `.fromMemory` snapshot factories.

## Performance Guardrails

- Sampling runs on async tasks, not the UI thread.
- History-backed charts on Memory and Temperature reload about every 20 s at the default rate, because each query flushes buffered history.
- Idle budget, checked by `scripts/perf_budget.py`: at most 5% of a core, 150 KB/s of disk writes and 70 MB of memory, with the dashboard and Settings closed.
- The app starts from AppKit, because a SwiftUI `App` whose only scene is `Settings` creates that window at launch. Do not reintroduce a SwiftUI scene.
- Hidden surfaces do no SwiftUI work: closing the full window releases it, covering or minimizing it swaps its content for a blank background, and hiding the menu bar panel keeps the panel but removes its content.
- The menu bar item draws from `MenuBarSummaryStore`, which publishes only real changes. `AppCoordinator.objectWillChange` is sent per batch only while the panel or full window is on screen.
- A sampling tick publishes what has arrived within 250 ms. Later providers publish as their own batch, and a provider still running is skipped on the next tick.
- `AppCoordinator.handle(batch:)` updates the UI before alerts and persistence. Blocking subprocess calls go through `ProcessListProviderSupport.runBlocking` to stay off the Swift cooperative pool.
- History stores buffer for 60 s, flush before any read and on quit, and drop a failed batch. Rollups and expiry run every 10 minutes, and WAL checkpoints every 4000 pages. They use WAL with `synchronous=NORMAL` while running, and `close()` returns the file to rollback mode so read-only tools can open it.
- Per-core and per-interface samples are live only and are not written to history.
- The temperature snapshot reaches UserDefaults at most once a minute, plus on quit.
- Free-space reads are cached for 60 s. `IOHIDTemperatureDataSource` keeps its client and sensor names, and refreshes the sensor list every 60 s.
- Chart input is downsampled to avoid heavy redraws.
- Windowed retrieval is bounded by ring-buffer capacity.
- Rail navigation uses plain buttons with single-key shortcuts. These only fire while the window is key and no text field has focus.
- Privileged temperature collection is throttled with cache (`5s`) and retry backoff (`5s`, `15s`, `30s`, `60s`) after failures.
- App-helper socket client uses bounded send/receive timeouts (`25s`) to avoid indefinite hangs during slower privileged reads.
- Enabling privileged mode and tapping retry both trigger an immediate privileged probe attempt.
- Temperature channel history is persisted in SQLite (`Application Support/PulseBar/temperature-history.sqlite3`) and queried via rollups (`1m`, `5m`, `30m`) for long windows.

## Implementation Defaults

- Sample interval default: `2s`
- Sample interval range: `1...10s`
- Windows: `5m`, `15m`, `1h`
- Temperature history windows: `1h`, `24h`, `7d`, `30d`
- Profiles: Quiet / Balanced / Performance / Custom
- Auto-switch rules default: disabled; AC -> Balanced, Battery -> Quiet
- Privileged temperature mode default: enabled
- Metric, memory and temperature channel history: persistent SQLite + bounded retention
- Throughput display default: `Bytes/s`
- Temperature alert default: disabled, threshold `92 C`, duration `20s`

## Privileged Temperature Failure Modes

- Helper binary missing
- Admin authorization cancelled/denied
- Helper socket unavailable/unreachable
- Helper command timeout or non-zero exit
- Helper command output deadlock/timeout from heavy sampler output (mitigated by file-backed command capture)
- IOHID symbols unavailable on current macOS build
- IOHID sensor events unavailable or invalid
- AppleSMC fan key decoding unavailable or model-specific mismatch
- Parser unable to extract valid Celsius values
- Command output supports no Celsius sensors on current macOS/tool variant
- Empty sensor set from command output

All failures degrade to standard thermal-state tracking while the app remains operational.

## Fan Control Status

- Direct fan write/control is explicitly deferred.
- Any future implementation requires safety-gate criteria and public/system interface validation before code-level control paths are added.

## Rail UI Notes

- `RailTheme` holds light and dark values; `DashboardPalette` maps onto it for shared chart and pane code. `RailDesignTests` checks 4.5:1 text contrast in both.
- Warning thresholds live in `RailStatusPolicy`: memory pressure 75/90%, disk free 10/3 GB or a failing SMART status, battery 20/10% while not charging, and serious or critical thermal state.
- `UnitsFormatter` still prints `C` and `Zero`; rail screens format through `RailFormat`.
- Dashboard layout, card order, section layout, sensor favorites and presets remain in saved settings, but no screen uses them now.
