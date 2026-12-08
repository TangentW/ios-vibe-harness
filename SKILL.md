---
name: ios-vibe-harness
description: Drive real iPhones and iOS simulators for AI-driven UI testing, debugging, and harness engineering on macOS. Use when the user asks to test an iOS/iPhone app, automate iPhone interactions, drive a real device, "tap around the app", capture iOS logs/screenshots/video, reproduce a bug on a phone, run an end-to-end flow on simulator or device, or do anything that needs to interact with a physical iPhone or iOS Simulator. Works in Cursor, Codex, Claude Code, and any agent that can run shell commands. Requires macOS + Xcode; does NOT require any third-party MCP server.
---

# iOS Vibe Harness

Use `bin/ios-harness` from this skill folder to drive iOS Simulator or an attached iPhone. Requires macOS, Xcode and Python 3.9+; helpers use the standard library. Runtime state and artifacts live in `~/.ios-vibe-harness` (`IOS_HARNESS_HOME` overrides it).

## Working loop

```bash
bin/ios-harness devices
bin/ios-harness use <udid>            # auto only when exactly one target exists
bin/ios-harness setup
bin/ios-harness session start regression
# Observe → act → verify
bin/ios-harness session stop         # finishes owned captures, verifies ZIP
# Optional full teardown:
bin/ios-harness end
```

Run `doctor` when setting up a host or diagnosing an environment failure. `setup` is required for UI interaction on both target kinds; run once, then reuse the running WDA and session. Rerun after `wda_unreachable`, device reconnection or a runner crash. `setup --force` rebuilds and relaunches; ordinary UI changes do not require it.

For a physical device, check Developer Mode, USB trust and Settings → Developer → Enable UI Automation when setup reports a corresponding failure. Signing needs an Apple ID in Xcode → Settings → Apple Accounts. Let the user handle sign-in, trust and keychain prompts. Native screenshots and crash retrieval can work without WDA on supported Xcode versions. Physical recording requires WDA plus FFmpeg (`brew install ffmpeg`).

All device commands accept `--udid ID` to override the saved target. Do not change the saved target when validating several devices; use explicit IDs. Commands emit one JSON result to stdout, progress to stderr, and nonzero status on errors. `scan` returning `matched:false` is a successful observation, not a successful assertion.

## Choose the smallest useful observation

- Use `scan --query "Label"` for an expected control. A miss returns no substitute controls, plus at most three nearby labels.
- Check several labels in the same UI snapshot with repeated `--query`: `scan --query "Email" --query "Password" --query "Sign In"`. Read each `results[].matched`; this performs one source request.
- Use `tap-on "Label" --wait 5s` when waiting only serves to locate a control before tapping. It polls and taps within one deadline.
- Use `wait-for "Success" --timeout 5s` to verify an action. Do not fetch another full scan when the returned evidence answers the question.
- Use a screenshot for layout, colors, clipping or an icon that the accessibility tree cannot explain. Open `preview_path` first. Open the full `path` or crop it when text/detail is unclear.
- Use `scan --include-unlabeled` if a visible icon is absent from normal scans. `describe --nested` includes unlabeled containers and is a larger fallback.
- Reobserve after UI transitions. Avoid long chains of unverified taps.

## Observation and actions

| Command | Behavior |
| --- | --- |
| `scan [--query TEXT ...] [--exact] [--identifier ID] [--region NAME] [--limit 30]` | Compact UTF-8 controls/text. `--limit 0` removes the cap. Identical labels at different positions remain distinct. |
| `describe [--at X,Y] [--nested] [--limit 80]` | Broader hierarchy; `--at` returns the smallest containing element and a few candidates. |
| `screen-size` | Current logical screen width/height in points. |
| `tap-on TEXT [--exact] [--region NAME] [--wait 5s]` | Visible, enabled match only. Equal best matches produce `element_ambiguous`; narrow the region or use an identifier. |
| `tap-on --identifier ID` | Match the accessibility name exactly. |
| `tap X Y [--duration SECONDS]` | Tap or hold, in logical points. |
| `swipe up\|down\|left\|right` or `swipe X1 Y1 X2 Y2 [--duration .25]` | Uses current geometry, including rotation. |
| `type "TEXT" [--submit]` | Focus a field first. `\n`/`\t` insert newline/tab; `--submit` sends Return. Output/transcript records length, not the typed value. |
| `clear-text` | Clears the focused element through WDA; reports failure if it cannot. |
| `button HOME\|LOCK\|SIDE_BUTTON\|VOLUME_UP\|VOLUME_DOWN` | WDA-supported hardware actions. SIRI/APPLE_PAY report unsupported. |
| `wait-for TEXT [--exact] [--identifier ID] [--timeout 10s]` | Wait for a visible match; returns the matched element. |
| `wait-for-stable [--timeout 5s]` | Compares two complete parsed snapshots; malformed source/transport failure cannot count as stable. |

Regions: `full`, `top-half`, `bottom-half`, `top-left`, `top-right`, `bottom-left`, `bottom-right`. `--pretty` expands JSON; `--verbose` keeps extra accessibility flags. Default matching is case-insensitive substring matching; `--exact` requires a whole field match.

A lost response to a mutating request returns `action_result_unknown`. Observe the device before retrying: the action may already have happened. Read-only HTTP requests may retry; actions are not blindly replayed.

## Screenshots and coordinates

```bash
bin/ios-harness screenshot --name result
bin/ios-harness screenshot --from /absolute/result.png --crop 0,600,1206,600
```

One capture produces a full PNG, a JPEG preview (long edge at most 1280 px, quality 70) and a metadata sidecar. Names are unique. `--from` reuses an image without touching the device; crop values are **source-image pixels**. Crop the original when inspecting fine text.

The result includes `path`, `preview_path`, `size`, `preview_size`, `logical_size`, `origin`, `original_size` and, when geometry is available, `preview_to_points` and `origin_points`. For a point `[x,y]` measured on the preview:

```
tap_x = origin_points[0] + x * preview_to_points[0]
tap_y = origin_points[1] + y * preview_to_points[1]
```

If `logical_size` is null, get `screen-size` before using image coordinates. Never assume that screenshot pixels equal device points. `--preview-max N` changes preview size; `--no-small` writes only the full image. Existing `--small`, `--inline-scale`, `--inline-format jpeg|png` and `--inline-quality` remain available. Prefer paths to `--inline`; base64 adds text tokens. `--inline-max` caps the encoded character count and returns `inline_dropped:true` if exceeded.

## Popups

`dismiss-popup [--auto|--allow|--deny]` looks only inside alerts/sheets and taps an exact known button. Explicit allow/deny never falls back to the opposite policy. If no appropriate button exists, it returns `found:false`. A failed tap returns an error. `--auto` uses the category policy in `data/popup_rules.json`, including declining trust/security prompts. Trust onboarding itself is a user action.

After an action likely to trigger a permission dialog, inspect/dismiss it and verify the outcome. `tap` and `tap-on` accept `--auto-popup`. To drain first-run dialogs, stop as soon as none is found:

```bash
for i in 1 2 3; do
  result=$(bin/ios-harness dismiss-popup --auto) || break
  printf '%s' "$result" | python3 -c 'import json,sys;sys.exit(0 if json.load(sys.stdin)["found"] else 1)' || break
  sleep 0.3
done
```

Policies and supported labels: [POPUP_CATALOG.md](references/POPUP_CATALOG.md). Unknown prompts need inspection; do not guess coordinates or consent.

## Apps, logs and artifacts

- `apps [--user|--system|--all] [--limit 200]`: defaults to user apps.
- `launch BUNDLE`, `terminate BUNDLE`, `install PATH`, `uninstall BUNDLE`, `openurl URL`.
- `reset-privacy BUNDLE [--service all|camera|...]`: simulator permission reset. It does **not** log out or erase app data. Before a negative login test, explicitly log out and verify the login screen.
- `logs [--bundle BUNDLE] [--since 30s] [--max 100] [--grep REGEX]`: bounded simulator log history. Physical logs need optional `idevicesyslog` and capture live output; `--since` cannot recover physical history.
- `logs --follow`: captures to a file. `session stop` stops only captures owned by that session before archiving.
- `crashlog [--latest|--all] [--bundle BUNDLE]`: returns report paths. Physical devices use CoreDevice's `systemCrashLogs` domain. Simulator reports come from the host DiagnosticReports folder; supply `--bundle` to avoid unrelated host reports.
- `record start [--name NAME]`, `record stop`: simulator recording uses simctl; physical recording uses WDA MJPEG + FFmpeg (10 fps, 1280 px long edge, no audio). Physical start waits for an encoded frame; stop waits for MP4 finalization. `session stop` also finishes its recordings. Physical recording keeps WDA stream settings unchanged.
- `status-bar clean|reset`: simulator screenshot status-bar override.
- `session start NAME [--description TEXT]`, `session info [--field path]`, `session stop`: archive workflow. Check that stop succeeds before sharing its ZIP.

## Build cache and troubleshooting

The default WDA ref is pinned to `v16.15.3`. Override with `IOS_HARNESS_WDA_REF` / `IOS_HARNESS_WDA_REPO` when deliberately testing another version. Source caches are keyed by repository/ref; existing older checkouts are preserved. Simulator and device builds have separate caches, invalidated by source commit, Xcode version, platform, team or bundle ID changes. `IOS_HARNESS_WDA_BUNDLE_ID` or `IOS_HARNESS_WDA_BUNDLE_PREFIX` controls signing identity; `IOS_HARNESS_WDA_PORT` controls the WDA HTTP port. `IOS_HARNESS_MJPEG_PORT` controls the recording stream port (default 9100); use the same value for setup and recording.

When a command fails, use its `error_code`, message and build/runner log. Do not infer a specific iOS bug from a generic launch failure. Inspect host permissions, signing, device lock/trust and runner exit details before retrying. Grant only the access needed for device tools when an agent sandbox blocks CoreDevice.

Read on demand: [TROUBLESHOOTING.md](references/TROUBLESHOOTING.md), [ADVANCED.md](references/ADVANCED.md), [EXAMPLES.md](references/EXAMPLES.md), [login-flow.md](examples/login-flow.md). Run repository regressions with `python3 -m unittest discover -s tests -v` (requires local HTTP socket access).
