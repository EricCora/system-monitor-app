# PulseBar

PulseBar is a local macOS menu-bar system monitor built in Swift + SwiftUI.
It is an original implementation inspired by iStat-style capabilities, with no copied UI or branding.

## MVP Status

Implemented in this repo:
- Menu bar summary v2 with compact / balanced / dense layouts, per-metric text, icon, or sparkline rendering, a configurable color palette, and a stacked battery icon with percentage and estimated time remaining; Settings can show any subset (including none, while retaining a PulseBar dashboard glyph)
- Overview-first popover with a scan-focused summary strip, customizable card dashboard, and restored detailed CPU, Memory, Battery, Network, Temperature, Disk, and Settings sections
- Unified chart windows across compact tabs and detached panes: 15m / 1h / 6h / 1d / 1w / 1mo, with optional minor gridlines and view-level LPF smoothing
- Persistent chart history across launches with shared chart-window rollups for metric, memory, and temperature history
- Compact 30-day persistence for metric, memory, and temperature history: the latest six hours retain individual samples; older history uses one-minute summaries while preserving offline gaps between sessions
- Providers: CPU (Mach user/system/idle + per-core + load average + uptime), Battery (IOKit power sources), Memory (Mach VM stats + reclaimability-based pressure + native warning/critical floor + swap usage + paging rates), Process CPU (`ps` top list with cache), Process memory (`ps` top list with cache), Network (`getifaddrs` aggregate + per-interface), Disk (free space + IOBlockStorageDriver read/write + SMART with combined fallback), FPS (ScreenCaptureKit compositor frame stream with display-refresh fallback when screen capture access is unavailable), GPU summary (private IOAccelerator/AGX performance statistics for processor + memory usage)
- Dashboard context enrichments: active network interface, SSID, VPN heuristics, private IP addresses, battery energy mode, significant-energy processes, sensor favorites, and sensor presets
- Temperature monitoring:
  - standard mode via `ProcessInfo.thermalState` (no privileges)
  - privileged mode via helper source chain: IOHID temperature sensors + AppleSMC fan probe + `powermetrics` fallback
  - Sensors overview card with favorites-first curation and a direct drill-down into the restored temperature detail surface with compact per-group max/avg/min rows, detached aggregate compare panes, shared chart windows, drag-to-zoom, and double-click reset
  - Temperature detail tab now keeps thermal-state history visible in standard mode and shows aggregate primary/maximum traces whenever those metric histories exist, even if privileged per-sensor channels are unavailable
- last-known privileged temperature snapshot persists across relaunches so quiet startup still shows sensors without triggering admin prompts
- Shared adaptive light/dark palette now applies across overview, detailed tabs, detached panes, chart controls, and settings so the popover no longer switches between polished and washed-out surfaces
- Dashboard cards reuse prepared rolling render models rather than rebuilding live Swift Charts for every refresh
- Startup latest-sample hydration uses a maintained latest-metric cache table instead of grouping the full metric history database on launch
- Profiles: Quiet / Balanced / Performance / Custom
- Power-source auto-switch rules (AC and Battery profile mapping)
- Settings persistence via `UserDefaults` + `settings.v4` migration model, including dashboard layout/order/visibility/density, chart readability preferences, menu bar display preferences, sensor favorites/presets, and per-surface chart-window memory
- Internal settings ownership now lives in `SettingsController`, while runtime presentation state and provider failures are published via `TelemetryStore`
- Global refresh frequency (`1s...10s`) that applies uniformly to the sampling engine, privileged temperature sampling, subprocess-backed providers, and menu-bar summaries
- Launch-at-login toggle using `SMAppService`
- Multi-rule alerts (CPU, temperature, memory pressure, disk free-space thresholds) with in-app recent alert history plus system notifications when running as an app bundle
- Powermetrics provider with parser, retry backoff, and status reporting
- Privileged helper executable (`PulseBarPrivilegedHelper`) with local IPC contract
- Shared chart preparation pipeline with stable series keys, centralized sanitization, revision-driven chart refreshes, and detached-pane viewport zoom support
- Feature-scoped presentation stores and diagnostics counters for compact surfaces, process polling, detached panes, and batch-handler timing
- Provider failure observability surfaced in Settings instead of silently swallowing sampling errors

## Requirements

- macOS 13+
- Apple Silicon tested target (M1+)
- Swift 6 toolchain
- Full Xcode recommended for the app UX workflow
- Current developer machine reference: macOS 26.2 on M1 MacBook Pro

## Build and Run

### Option A: Swift Package (works with CLI toolchain)

```bash
swift build
swift run PulseBarApp
```

### Option B: Xcode

1. Install full Xcode.
2. Point developer tools to Xcode:
   ```bash
   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
   ```
3. Open the package/project in Xcode and run `PulseBarApp`.

## Launch at Login

PulseBar uses `SMAppService.mainApp`.
- In debug and unsigned contexts, registration may fail depending on launch location and signing.
- The Settings screen surfaces success/failure status text.
- App Control is available from Settings and the menu-bar dashboard; dashboard restart/quit controls confirm once before closing, and restart reopens the current app bundle or development executable.

## Privileged Metrics (Optional Mode)
Privileged temperature sampling is enabled by default for local personal builds.
- App process remains unprivileged; privileged sampling runs through `PulseBarPrivilegedHelper`.
- Helper source chain: IOHID temperature services first, AppleSMC fan telemetry probe, then `/usr/bin/powermetrics` sampler fallback.
- Some macOS/tool versions expose only power or thermal-pressure data via `powermetrics`; when that happens, PulseBar still prefers IOHID Celsius sensors and degrades to standard thermal state only if privileged sources are unavailable.
- Fan parity gate: if fan hardware is detected but no RPM channels are decoded, UI surfaces an explicit parity-blocked status.
- Enabling privileged mode may trigger a macOS admin authentication prompt.
- Launching PulseBar does not auto-trigger administrator elevation; it first probes direct app-side IOHID channels, then reuses an already-running helper, and otherwise keeps the last-known sensor snapshot visible until you explicitly retry privileged sampling.
- Privileged mode now performs an immediate probe on enable/retry so status updates are not delayed until the next sampling tick.
- Helper payload now includes channel metadata (`temperatureCelsius` + `fanRPM`), source chain, and source diagnostics.
- Helper IPC now uses a user-scoped runtime directory with locked-down permissions and peer-UID validation instead of a world-writable fixed `/tmp` socket.
- If helper binary is missing, build it once:
  ```bash
  swift build --product PulseBarPrivilegedHelper
  ```
- If admin auth is unavailable/cancelled or helper communication fails, PulseBar remains operational and continues standard thermal-state monitoring.

## FPS and GPU Telemetry Notes

- GPU processor and memory percentages now come from private IOAccelerator / AGX `PerformanceStatistics` counters.
- FPS can use the live compositor frame stream from ScreenCaptureKit when enabled in Settings.
- Live compositor FPS capture is off by default.
- If ScreenCaptureKit cannot start because screen capture access is unavailable, PulseBar falls back to the display's live refresh rate and surfaces a status note in the CPU tab.

## Privileged Helper Target

Run helper manually (advanced/debug):

```bash
.build/debug/PulseBarPrivilegedHelper --socket "$TMPDIR/PulseBar/pulsebar-temp.sock" --expected-uid "$(id -u)"
```

## Disk Throughput Note

Disk read/write split now uses IOBlockStorageDriver cumulative byte counters where available.
Rates use per-device baselines, so newly attached devices and counter resets do not create throughput spikes. Network totals likewise sum valid per-interface deltas across interface changes.
If split counters are unavailable, PulseBar falls back to combined throughput via `iostat`.

## Measurement Reliability

- Memory pressure percentages are estimates, labeled accordingly in charts and alerts. Available-memory percentage and the OS pressure state are read separately.
- Process-list polling drains output while `ps` runs and times out after five seconds.
- Direct IOHID and helper temperature samples share alert evaluation. Failed helper probes preserve the last-known display reading without adding samples during retry backoff.
- Helper restart checks the saved PID against the expected executable before termination.
- Disk subprocesses drain their output concurrently and time out after five seconds.
- Alert duration timers restart after observation gaps longer than 30 seconds; missing observations do not prove a continuous threshold violation.

## History Storage

History lives in `~/Library/Application Support/PulseBar`. All three stores retain at most 30 days. The latest six hours use individual samples; older complete minutes retain weighted averages. Scalar summaries also retain minima, maxima, and their observation timestamps. Memory summaries average the complete component vector so stacked totals remain coherent. Charts continue to show averages and do not fill missing minutes.

Samples are buffered and commit as checked batches once a minute, on any read, and on quit, so a crash or failed write can lose up to 60 seconds. The databases use WAL while PulseBar runs and return to rollback mode on a normal quit. Per-core and per-interface values are shown live and are not stored. Indexed maintenance rolls up at most one hour per pass and removes all expired rows, including after a long shutdown. New databases use incremental vacuum to return freed pages to macOS. Runtime storage failures appear in the existing Settings diagnostics.

Legacy databases can be rebuilt compactly while PulseBar is stopped using `python3 scripts/compact_history.py --help`. The migration builds and verifies new databases before installation and retains the originals until the replacement has been verified. Removing rows alone does not shrink legacy SQLite files.

## Fan Control Status

Fan write/control is not implemented.
Current roadmap status is a safety-gated feasibility track only; no fan control write path ships without explicit go/no-go criteria being met.

## Packaging for Local Usage

Unsigned local builds may trigger Gatekeeper warnings.
If needed for personal usage:
- Build and install the app (single copy in `/Applications`):
  ```bash
  ./scripts/package_app.sh
  ```
- Relaunch after changes:
  ```bash
  ./scripts/relaunch_app.sh
  ```
- Keep a dist-only bundle without installing (not recommended for daily use):
  ```bash
  ./scripts/package_app.sh --dist-only
  ```
- Use Finder > Open on first launch if macOS warns about the unsigned local build

## Documentation Index

- `/Users/Eric/Documents/system_monitor_app/docs/architecture.md`
- `/Users/Eric/Documents/system_monitor_app/docs/roadmap.md`
- `/Users/Eric/Documents/system_monitor_app/docs/dev-notes.md`
- `/Users/Eric/Documents/system_monitor_app/docs/agent-doc-maintenance.md`

## Testing

```bash
swift test
```

`python3 scripts/perf_budget.py` checks the running app against its idle budget (5% CPU, 150 KB/s of disk writes, 70 MB of memory).

Covers ring buffer behavior, downsampling logic, units formatting, and alert-rule evaluation.
Additional tests cover detached-pane placement and hover-delay behavior, per-surface chart-window persistence, chart-window migration/bucketing rules, thermal-state mapping, temperature-history storage/rollups, memory-history storage/rollups/pruning, generic metric-history persistence, memory provider paging, native-pressure fallback behavior, metric-history migration cleanup for legacy pressure samples, process-memory parsing/cache fallback behavior, process-CPU parsing, composite privileged source fallback behavior, powermetrics parsing, profile-settings migration/backfill compatibility, metric codable/storage-key coverage (including associated interface metrics), battery/disk parser behavior, CPU user/system/idle samples, privileged IPC payloads (including legacy payload compatibility), and privileged provider channel/status metadata behavior.
