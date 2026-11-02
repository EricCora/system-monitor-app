# Decisions

## 2026-11-01: Start the app from AppKit, not a SwiftUI `App`
A SwiftUI app whose only scene is `Settings` created that window on every launch, and it kept re-rendering while hidden. It cost about 10 points of CPU. An empty `Settings` scene still opened an empty window, so the scene had to go. The menu bar item and dashboard panel were already AppKit-owned. We now build the main menu ourselves, because SwiftUI no longer supplies Quit or the text-editing shortcuts.

## 2026-11-01: Buffer history writes for 60 seconds and use WAL
Writing every 2 seconds with a rollback journal and full syncs produced about 1.8 MB/s. Accepted cost: a crash or a failed flush can lose up to 60 seconds of history, since failed batches are dropped rather than retried, as they were before. Reads flush first, and a normal quit flushes and closes the databases.

## 2026-11-01: Stop persisting per-core and per-interface samples
No chart reads their history, and they were about half of all metric rows. They remain available live. Existing rows expire through normal retention.

## 2026-11-01: Keep the dashboard panel but drop its content while hidden
Keeping the SwiftUI tree alive would repeat the hidden Settings window problem, because its stores keep publishing. The panel and hosting view survive, so only the content rebuilds on open.

## 2026-11-01: Publish slow providers separately
A tick publishes whatever has arrived by a 250 ms deadline. Later providers publish as their own batch with the tick's timestamp, and a provider still running is skipped on the next tick so it can't pile up.
