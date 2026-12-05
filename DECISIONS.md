# Decisions

## 2026-11-01: Start the app from AppKit, not a SwiftUI `App`
A SwiftUI app whose only scene is `Settings` created that window on every launch, and it kept re-rendering while hidden. It cost about 10 points of CPU. An empty `Settings` scene still opened an empty window, so the scene had to go. The menu bar item and dashboard panel were already AppKit-owned. We now build the main menu ourselves, because SwiftUI no longer supplies Quit or the text-editing shortcuts.

## 2026-11-01: Buffer history writes for 60 seconds and use WAL
Writing every 2 seconds with a rollback journal and full syncs produced about 1.8 MB/s. Accepted cost: a crash or a failed flush can lose up to 60 seconds of history, since failed batches are dropped rather than retried, as they were before. Reads flush first, and a normal quit flushes and closes the databases. Later, disk writes still settled above budget, so rollups and expiry moved to every 10 minutes and WAL checkpoints to every 4000 pages; each WAL can reach about 16 MB.

## 2026-11-01: Stop persisting per-core and per-interface samples
No chart reads their history, and they were about half of all metric rows. They remain available live. Existing rows expire through normal retention.

## 2026-11-01: Keep the dashboard panel but drop its content while hidden
Keeping the SwiftUI tree alive would repeat the hidden Settings window problem, because its stores keep publishing. The panel and hosting view survive, so only the content rebuilds on open.

## 2026-11-01: Publish slow providers separately
A tick publishes whatever has arrived by a 250 ms deadline. Later providers publish as their own batch with the tick's timestamp, and a provider still running is skipped on the next tick so it can't pile up.

## 2026-11-01: Replace the dashboard with a menu bar panel and rail window
The owner chose direction B7 from a design canvas: a monospaced instrument look with a rail of metrics and one focused screen. Quick glances go to a small panel and detail to a separate window, in both light and dark. Overview is gone because the rail always shows all six metrics. Colour means selection or data; red means attention.

Dropped from the UI: Overview cards and their layout settings, per-section ordering for CPU and Memory, sensor favorites and presets (which only fed Overview), and hover previews, since charts now open on click. Saved values for these stay, so restoring any of them is possible.

## 2026-11-01: Take rail content off the SwiftUI graph while the window can't be seen
A live window keeps its stores publishing even when covered or minimized, the same cost as the old hidden Settings window. So the window shows a blank background unless it's on screen, and closing it releases it.

## 2026-12-05: Find the old helper's command with pgrep, not /bin/ps
Before launching the privileged helper, the cleanup kills the previous one only if its pid still runs the helper's own path. It read that command with `/bin/ps`, which is setuid, and macOS won't start a setuid program inside a sandbox (measured: even an allow-everything `sandbox-exec` profile refuses it). There the check found nothing and killed nothing, which failed a test in AgentRunner's sandbox. It now reads `pgrep -lf .` and picks the pid's line; `pgrep` isn't setuid and works in the sandbox. The match on the helper path is unchanged. A test checks that every program the command runs is non-setuid.
