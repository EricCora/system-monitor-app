# PulseBar

macOS menu bar system monitor (Swift package, AppKit + SwiftUI).

## Verify
Run `swift test` before calling work done. After performance-related changes, also install the app and run `python3 scripts/perf_budget.py`.

## Install
`./scripts/package_app.sh` builds and installs to `/Applications/PulseBar.app`, then `./scripts/relaunch_app.sh` restarts it.

## Rules
- Keep docs in step with code, as set out in `docs/agent-doc-maintenance.md`.
- Record decisions in `DECISIONS.md`.
- Hidden surfaces must do no SwiftUI work: no live `NSHostingView` content may stay observing stores while it can't be seen.
- Nothing on the sampling path may block the main thread or the Swift cooperative pool.
