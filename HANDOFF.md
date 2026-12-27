# Handoff: feat/perf-test-slim

Helm used about half a CPU core while one project ran and nothing changed, even with its window hidden. It now uses under 1%.

## Results

| Measure | Before | After |
|---|---|---|
| Release app, window hidden, 8 projects, one running, no changes | 47% CPU | 0.4% CPU |
| Observable updates from polling when nothing changed (4 s) | 216 | 0 |
| Avatar redraws in a full workspace (4 s) | 588 | about 260 |
| Window layout passes caused by avatars (4 s) | 588 | about 97 |
| Browser tests (14, warm OCR) | 48 s | 14 s |
| End-to-end tests that need no built app (205 run) | about 400 s of test time, one at a time | 66 s |
| End-to-end tests, all tiers with a built app (236 run) | not measured | about 2 min |

The CPU figures come from three alternating runs of each build (46.7 to 48.3% before, 0.3 to 0.4% after), once the one-off OCR model compile had finished. The 400 s is the sum of the individual test durations, not a timed serial run.

## What was wrong

1. **Polling.** Every 300 ms the store re-read every project and rewrote every observable dictionary, so SwiftUI re-rendered with nothing new. The poll now asks SQLite whether anything changed (`HelmDatabase.revision()`) and skips the reads if not. Writes of equal values are dropped by `setIfChanged`. A failed refresh clears the saved revision, so the next poll retries.
2. **Hidden window.** `AppDelegate` counted the menu-bar item as a visible window, so avatars never paused. Only windows that can become main count now.
3. **Avatars.** Each one ran its own 24 fps clock, and each tick laid out the whole window. They now share `BotClock`: 24 fps when active, 8 fps when idle or completed.

## Tests

- The browser suite is four suites that run side by side. No test was removed.
- `e2e/run_e2e.sh` runs 6 tests at a time on this Mac (`-j 1` for one at a time). It warms the OCR model first, because simultaneous first uses after a rebuild fail inside Apple's Vision framework. Leak checks wait up to 30 s for new Chrome processes and power assertions to go, since parallel tests own some too.
- Three assertions were out of date and failed before this branch: T5_ADV_05 and T5_ADV_11 ignored the goal-result message added in v0.3.0, and T4_E2E_05 expected the retired VM entitlement.
- `Tests/HelmAppTests/PollingTests.swift` is new: unchanged data must not notify, and a write from another process must appear.

## Removed

Nine VM error cases that nothing threw and 23 unreferenced declarations.

## Final checks

- `swift build --build-tests` and the Release `xcodebuild` pass.
- `swift test`: 197 tests pass (5, 130, 14 and 48).
- `e2e/run_e2e.sh` with a built app: 236 pass, 1 skipped, in 147 s including the OCR warm-up after a rebuild.

Do not start `swift test` and the end-to-end run together right after a rebuild. Both compile the OCR model for `helmctl`, and six OCR tests failed that way once. Run one after the other and they pass.

Before and after snapshots (light and dark, steady and exception) look the same. A Codex review raised four medium issues. All four were fixed; the fixes were not reviewed again.

## Not verified

- CPU with the window visible: the screen was locked, so only redraw and layout counts were measured. Look at the idle avatars once on a real display; 8 fps should look the same.
- `ProjectCanvasView.swift` (2,356 lines) was left alone. Its length is not a runtime cost.
- The live provider smoke test (T1_F3_05) needs `HELM_LIVE_LLM=1` and was skipped.
