# Rail UI redesign

**Status:** Accepted

## Problem
The dashboard looked cluttered: a tall header pushed content halfway down the panel, nearly everything was boxed, colours changed per section, and developer controls sat on main screens. It was also one large surface for both quick glances and deep dives.

## Outcome
- Clicking the menu bar item opens a small panel showing six metrics and the top processes.
- A separate window shows a rail of six metrics, plus Settings, with one focused screen for each.
- Both follow the macOS light or dark setting, with text at 4.5:1 contrast or better in each.
- Colour means selection and data; red means a metric needs attention.
- Every rail item can be reached by the single-key shortcut shown on it.
- With the panel and window closed, minimized or fully covered, no SwiftUI view observes telemetry, and the idle budget in `scripts/perf_budget.py` still passes.

## Constraints
- Confirmed: saved settings and history keep working, with no migration.
- Confirmed: zoomable chart panes and sensor comparison remain available.
- Confirmed: the owner chose direction B7 from the design canvas and wants both themes.
- Assumed: warning thresholds in `RailStatusPolicy` are sensible starting values.

## Non-goals
- New metrics, process actions and background top-process sampling.
- Redesigning the menu bar item, whose style and colour stay user-configurable.

## Approach
- Rebuild the screens on the existing stores and chart pipeline.
- Restyle the shared palette so detached panes match.
- Keep Settings' working controls, restyled and with a shorter list of sections.

## Verification
- `swift test`, including warning thresholds, rail rows, window lifecycle and a contrast check of both themes.
- `scripts/perf_budget.py` on the installed app.
- Off-screen renders of every screen in both themes, reviewed by eye.
- A person still needs to try clicks, shortcuts and the look of the live menu bar panel.

## Open questions
None
