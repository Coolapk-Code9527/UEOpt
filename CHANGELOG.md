# Changelog

## Unreleased (post-v1.3 development version, this repository)

AI-assisted fixes and optimization after the Nexus Mods v1.3 release. Not yet published on Nexus Mods; pending in-game re-testing before the next release.

- Readback correctness: small-value targets (e.g. `foliage.MinimumScreenSize`) are now compared with a relative tolerance; zero/fractional targets must be confirmed via the float read, so a game resetting a value to 0 is reported as overridden instead of absent.
- A single failed CVar read or command no longer kills the whole verification pass or the watchdog; only a missing readback API disables readback.
- Watchdog hardening: checks never stack while the game thread is blocked, the tick chain survives errors, stale drift results are discarded, and a replay that never dispatched does not consume the drift-retry budget.
- Follow-up passes start from when the first pass actually completed on the game thread, and are no longer cancelled by newer level/streaming events.
- Registry self-check runs before hooks are registered and also validates field names, missing level values, and delay constants.
- `REMOVE.gi = true` now also skips GI-only sub-parameters.
- Optional timing logs (`DEBUG_LOG`) for snapshot / dispatch / readback phases.
- Default preset unchanged in size: `LEVEL = 3` dispatches 100 commands, 24 of them in follow-up passes. Local mock harness passes in both `readback` and `plain` modes.

## v1.3 (Nexus Mods, 2026-12-03)

- Current Nexus Mods release. Lightweight UE4SS Lua performance preset for UE4 / UE5 games: rendering and streaming CVar tweaks applied automatically on level/cell loads, with debouncing and single-batch serial queueing, bilingual in-script comments, and `LEVEL` switching in `Scripts/main.lua`.
