# PulseBar performance overhaul

**Status:** Accepted

## Problem
PulseBar feels slow next to iStat Menus. Measured on an M1 with 8 GB: 14–20% of a core (iStat's menu process: 2%), a main thread busy 2.7–3.7 s per 20 s, 92–103 MB of memory, and 1.5–2.0 MB/s of disk writes (30 GB in 4.9 hours). A hidden Settings window causes most of the CPU use.

## Outcome
With the dashboard closed and no window open, on the same machine:
- No window exists after launch.
- CPU averages at most 5% of a core and the main thread is busy under 0.5 s per 20 s.
- Disk writes average at most 150 KB/s over 2 minutes or more.
- Memory is at most 70 MB after 2 minutes.
- Closing Settings or the dashboard stops all their SwiftUI updates.
- A slow provider or disk write cannot delay fresh menu bar values.

## Constraints
- Confirmed: existing history databases stay readable, with no data migration beyond the SQLite journal mode.
- Confirmed: a crash or failed flush loses at most 60 s of unflushed history; normal quit loses none.
- Confirmed: charts and queries still see samples that have not been flushed yet.
- Confirmed: Quit, Settings and text-editing keyboard shortcuts keep working without a SwiftUI `App`.
- Assumed: per-core and per-interface values are only needed live, because no chart reads their history.

## Non-goals
- Moving the repository out of iCloud Drive, which is the owner's decision.
- Changing sampling intervals, retention or chart design.
- Cleaning up old per-core and per-interface rows, which expire with normal retention.

## Approach
- Start from AppKit, with no SwiftUI scene, and release the Settings window on close.
- Buffer history writes for 60 s, use WAL with `synchronous=NORMAL`, and persist only metrics that have a history reader.
- Cache free-space reads for 60 s, reuse the HID client and sensor names, and run blocking subprocesses off the Swift cooperative pool.
- Update the UI before alerts and persistence, and publish providers that miss a short tick deadline as separate later batches.
- Give the menu bar its own deduplicated store, and notify coordinator observers only while a surface is visible.
- Keep the dashboard panel alive and remove its content while hidden.

## Verification
- `swift test`, including regression tests that fail on the previous behaviour.
- `scripts/perf_budget.py` against the installed app, checking the CPU, disk and memory limits above.
- A profile and a window listing from the installed app.
- Automated checks can't judge how dashboard opening feels; that needs a manual check.

## Open questions
None
