---
name: ios-vibe-harness
description: Drive real iPhones and iOS simulators for AI-driven UI testing, debugging, and harness engineering on macOS. Use when the user asks to test an iOS/iPhone app, automate iPhone interactions, drive a real device, "tap around the app", capture iOS logs/screenshots/video, reproduce a bug on a phone, run an end-to-end flow on simulator or device, or do anything that needs to interact with a physical iPhone or iOS Simulator. Works in Cursor, Codex, Claude Code, and any agent that can run shell commands. Requires macOS + Xcode; does NOT require any third-party MCP server.
---

# iOS Vibe Harness

A self-contained skill for AI-driven iOS UI testing on **real iPhones** and the **iOS Simulator**. Everything ships in this folder — no npm package, no MCP server, no Python pip install. You control the phone by invoking a single CLI: `bin/ios-harness`.

## When to use

Use this skill when any of the following is true:

- The user asks you to test, drive, debug, or automate **a real iPhone** or **the iOS Simulator**.
- The user wants you to "tap around" or "find bugs" in an iOS app.
- The user wants you to reproduce / verify an iOS bug, capture screenshots, or pull logs from a phone.
- The user mentions WebDriverAgent (WDA), `xcrun simctl`, `xcrun devicectl`, or asks to interact with a connected iPhone.
- The user wants an end-to-end iOS flow (e.g. login → onboarding → settings) executed and screenshotted.

Do **not** use this skill for: pure web testing (use a browser tool), Android device control, or static iOS source-code analysis only.

## Mental model

You — the AI — are the test orchestrator. The skill gives you:

1. A **CLI** (`bin/ios-harness <verb>`) for every primitive operation. All output is JSON by default so you can parse it.
2. A **WebDriverAgent (WDA) HTTP bridge** that the CLI manages for you. Both real iPhones and simulators are driven through WDA so the action vocabulary is identical.
3. A **session folder** (`~/.ios-vibe-harness/sessions/<id>/`) where every screenshot, log, and action you take is archived for reproducibility.
4. A **popup auto-dismisser** — iOS pops up permission dialogs, "Trust This Computer", "Save Password?", iOS update banners, etc. without warning. The skill knows how to detect and handle them.

You run commands; you read JSON; you decide what to do next. There is no MCP server in the loop.

## Setup once per project

Nothing to install — just run the doctor:

```bash
bin/ios-harness doctor
```

The doctor checks Xcode, the Xcode license, command-line tools, that `python3` is available, and reports anything missing with a fix command. Re-run after fixing.

## Standard workflow

The canonical loop is:

```
1.  doctor                        (only when something looks off)
2.  devices                       (find what's connected)
3.  use <udid|auto>               (lock onto one target)
4.  setup                         (always — fast no-op if WDA is already running)
5.  session start <name>          (start artifact archive — recommended)
6.  ... interactive loop ...
       screenshot
       scan [--query "..."]       (find an element)
       tap <x> <y>   OR   tap-on "Label"
       type "..."
       wait-for "..."             (wait until an element appears)
       dismiss-popup              (after taps that may trigger permissions)
       logs --since 10s           (peek device console)
   ... repeat ...
7.  session stop                  (zips artifacts and prints the path)
8.  end                           (release WDA — optional, on full teardown)
```

You should always think:

> "Take a screenshot or scan → reason about it → take ONE action → verify with another screenshot/scan → repeat."

Never chain more than 2-3 blind actions without re-observing. iOS UI changes asynchronously (animations, popups, lazy-loaded content) and will desync your coordinates fast.

## CLI reference

All commands accept `--udid <id>` to pick a specific target; without it the "current" target (set by `use`) is used. All commands print JSON to stdout unless `--text` is passed; errors go to stderr with a non-zero exit code AND a JSON object on stdout describing the error.

### Discovery & lifecycle

- `doctor` — Verify the host environment. Prints a checklist of `pass`/`fail` items with `fix` suggestions.
- `devices [--wait <seconds>]` — List booted simulators and connected physical iPhones. Returns `{simulators:[...], physical:[...]}` plus a `hint` field when both lists are empty. `--wait` polls until at least one device appears or the deadline elapses; only useful in the narrow case where the user just (re)plugged an iPhone and the CoreDevice tunnel hasn't finished re-handshaking. **Do not use `--wait` to "fix" empty results in general** — most empty results come from a sandbox issue (see Troubleshooting), not from timing. For Codex specifically, see `references/TROUBLESHOOTING.md` → *Codex sandbox blocks devicectl*.
- `use <udid|auto>` — Pick a default target. `auto` picks the only available device, or fails with `target_ambiguous` if there's more than one.
- `current` — Print the currently selected target.
- `setup [--force]` — Build / install / launch WebDriverAgent on the selected target. **Required for both simulator and physical device** (the simulator also needs WDA running as an XCUITest target). Idempotent: a running WDA is a fast no-op (~2 s); first build on a real device is 1–3 min, on simulator ~30 s. `--force` wipes the cached DerivedData and rebuilds (use it after changing your Apple Developer team or `IOS_HARNESS_WDA_BUNDLE_PREFIX`). The build automatically rewrites the WDA bundle id from the upstream `com.facebook.*` namespace to one under your team — Apple won't sign the original.

  **Before the very first `setup` on a physical iPhone, tell the user to verify these on the device** (you cannot detect them from the Mac side):

  1. Settings → Privacy & Security → **Developer Mode → On** (and restart the phone if you just turned it on).
  2. Settings → **Developer** (this menu only appears after Developer Mode is on) → **Enable UI Automation → On**. **Do not skip this.** It is off by default and is the #1 cause of `wda_ui_automation_disabled` (runner installs fine, then iOS blocks XCUITest from taking control).
  3. iPhone trusts this Mac (tap **Trust** when prompted on first USB connect).

  After `setup` finishes, every subsequent run is a fast no-op as long as WDA stays alive on the device.
- `end` — Release the WDA session, kill background watchers, clean up. Safe to call any time.

### Observation

- `screenshot [--name X] [--inline] [--small] [--inline-format jpeg|png] [--inline-quality 70] [--inline-scale 2] [--inline-max 200000]` — Save a full-resolution PNG to the session folder. Returns `{path, size:[w,h]}`. By default **only the PNG is written** (so IDE preview panes always show a clean, full-size image). Pass `--small` to also write a JPEG thumbnail next to it. Pass `--inline` to additionally embed a base64 thumbnail in the response (default JPEG q70 @ 1/2 scale, hard-capped at 200 KB; if exceeded, the payload is dropped and `inline_dropped: true` is set in the response).
- `scan [--region full|top-half|bottom-half|top-left|top-right|bottom-left|bottom-right] [--query "Login"] [--limit 30] [--pretty] [--verbose] [--include-unlabeled]` — Find interactive elements. Returns `{elements:[{type, label, name?, value?, frame:[x,y,w,h], center:[x,y]}], warning?, truncated?, total?}`. Output is **compact JSON by default** (~60% smaller than pretty); pass `--pretty` for human reading; `--verbose` keeps `enabled`/`visible`/`accessible` flags; `--limit` caps element count (default 30 — the rest get summarized via `truncated:true, total:N`). Null and redundant fields are stripped automatically.

  **`--include-unlabeled` is important for SwiftUI / icon-only UIs**: by default `scan` drops elements with no label/name/value (the bulk of XCUITest's noise comes from these). But many apps have tappable icon buttons that lack `accessibilityLabel` — they look perfectly clickable in the screenshot but are invisible to a default `scan`. **If your screenshot clearly shows a button you cannot find with `scan` or `scan --query`, re-run with `--include-unlabeled`**; the elements will be tagged `unlabeled: true` so you know they're position-only candidates. As a last resort, `describe --nested` shows the full tree.
- `describe [--at X,Y] [--nested] [--limit 80] [--pretty] [--verbose]` — Full UI hierarchy. Use sparingly — output can still be large even after limits. With `--at` returns only the smallest element containing that point plus 5 candidates. With `--nested`, also keeps unlabeled containers (much larger).
- `screen-size` — Returns the device's logical width/height in points.

### Interaction

- `tap <x> <y> [--duration s] [--auto-popup]` — Tap. `--auto-popup` runs `dismiss-popup` 800 ms after the tap.
- `tap-on "<query>" [--region full] [--auto-popup]` — High-level: scan, find best match, tap its center. Picks the strongest scoring match (exact label > exact name > substring). Inspect a screenshot if the wrong element gets tapped.
- `swipe <x1> <y1> <x2> <y2> [--duration s]` OR `swipe up|down|left|right` — Swipe between two points, or use a direction shorthand from screen center.
- `type "<text>" [--submit]` — Type into the focused field. `\n` inserts a literal newline (works in multi-line text views), `\t` inserts a tab. **Pass `--submit` to additionally send a RETURN key after the text** — that's what triggers "submit" / "search" / "next field" semantics in single-line forms (e.g. login screens). Without `--submit`, no RETURN is sent.
- `clear-text` — Clear the currently focused field via WDA `/clear`, with backspace fallback.
- `button HOME|LOCK|SIDE_BUTTON|VOLUME_UP|VOLUME_DOWN|SIRI|APPLE_PAY` — Hardware button press.
- `wait-for "<query>" [--timeout 10s] [--region full]` — Poll `scan` until an element matching the query appears, or timeout. Returns the matched element.
- `wait-for-stable [--timeout 5s]` — Wait until two consecutive UI snapshots are identical (animation done).
- `dismiss-popup [--auto|--allow|--deny]` — Detect and tap one of the well-known iOS popup buttons. `--auto` (default) chooses the safer option per popup category. Returns `{found, label, action}`.

### App management

- `apps [--user|--system|--all] [--limit 200] [--pretty]` — List installed apps with bundleId + display name. **Defaults to `--user` only** (System apps are usually noise) — pass `--system` or `--all` to widen. Output is compact JSON.
- `launch <bundleId>` — Launch (or activate) an app.
- `terminate <bundleId>` — Force-quit an app.
- `install <path>` — Install a `.app` (sim) or `.ipa`/`.app` (device).
- `uninstall <bundleId>` — Remove an app.
- `openurl "<scheme://...>"` — Trigger a URL scheme (deep link).
- `reset-privacy <bundleId> [--service all|location|camera|microphone|photos|contacts|calendar|reminders|motion|tracking|...]` — Revoke a privacy grant so a re-prompt fires next launch. Simulator only.

### Diagnostics & artifacts

- `logs [--bundle X] [--since 30s] [--max 100] [--grep "regex"] [--follow]` — Stream device/sim console logs. Default cap is 100 lines (compact JSON `{count, lines}`); `--grep` filters before truncation; `--follow` runs in background and writes to the session file (no inline payload).
- `crashlog [--latest|--all] [--bundle X]` — Pull crash reports for the device into the session folder. Returns paths only, never file contents.
- `record start [--name X]` / `record stop` — Screen recording. Returns the `.mp4` path; the file goes to the session folder. Simulator only.
- `status-bar clean` / `status-bar reset` — Override the simulator status bar to a clean look for screenshots / restore.
- `session start <name> [--description "..."]` / `session stop` / `session info [--field path]` — Manage the artifact session. `session info` returns a compact summary plus the last 10 transcript events; the full transcript stays on disk.

## Physical iPhone reality check (iOS 17.4+ / iOS 18 / iOS 26)

The simulator path is **rock solid**. The physical-device path depends on Apple's CoreDevice / XCTest infrastructure, which has gotten progressively more brittle since iOS 17.4 and is especially flaky on iOS 26 + Xcode 26 + iPhone 17-class hardware. The most common symptom is `wda_ui_automation_disabled` (DTX channel refused, exit 74) **even when every documented prerequisite is satisfied**.

If you're driving a real iPhone and `setup` fails after build/install succeed, walk the user through these in order — each step is no-cost and might fix it:

1. **Verify the user toggled "Enable UI Automation"** at Settings → Developer (this is the #1 cause and easy to miss; see the `setup` description above).
2. **Restart the iPhone** (hold side + volume → slide to power off → wait 5 s → power on → unlock). Restarting clears stuck CoreDevice / DTX daemon state on the device. Anecdotally fixes ~30% of post-build DTX failures with no side effects. After reboot: `bin/ios-harness devices --wait 15` to confirm the tunnel is back, then `bin/ios-harness setup --force`.
3. **Reconnect USB** (unplug, wait 5 s, replug, accept any iOS prompts). CoreDevice tunnel renegotiation sometimes resolves DTX state.

If after these the runner still won't bind, **fall back to the simulator for now** — most testing scenarios don't actually need real hardware. Tell the user honestly: "Your iPhone has hit the iOS 26 / Xcode 26 XCTest-runner DTX issue — Apple's automation infrastructure is still unstable on this combo. The simulator path works perfectly. We can switch to that, or you can come back to the iPhone after Apple's next Xcode update."

Real hardware is **only required** for: camera/sensors, Apple Pay, real push notifications, Bluetooth/NFC, real-world performance profiling, or if you specifically need to exercise something the simulator stubs out. For most app behavior verification, the simulator is faster, more reliable, and free of these issues.

## Popup handling — read this carefully

iOS will inject blocking dialogs at the worst moments. You must defend against them:

1. **Whenever you tap something that may trigger a permission**, follow up with `dismiss-popup --auto` (or chain with `tap --auto-popup`). Examples: tapping "Allow Location", first camera/microphone use, opening a deep link, signing in with Apple, the first time an app uses notifications.
2. **Whenever a screen is unexpectedly empty / your action seems no-op**, run `dismiss-popup` once before re-scanning — a transparent system overlay may be on top.
3. `**dismiss-popup` is safe to call when no popup exists** — it returns `{found: false}` and does nothing.
4. `**dismiss-popup --auto` decision rules** (encoded in `data/popup_rules.json`):
  - System permissions (location, camera, mic, notifications, contacts, motion): tap **Allow** / **Allow While Using App** by default. The user usually wants the happy path. Override with `--deny` if you suspect a permissions test.
  - "Trust This Computer", iOS keychain dialogs, "Update Now", iOS update banners: tap **Cancel/Not Now/Later**. Never trust-prompt-spam.
  - Soft prompts ("Rate this app", "Save Password?", "AutoFill"): tap **Not Now** / **Cancel**.
  - Custom in-app modals (the dismisser does not match): you must handle them yourself with `scan` + `tap`.
5. The dismisser logs every decision into the session transcript so reviewers can audit.

If popups keep blocking your test:

- Run `reset-privacy <bundleId>` between attempts, then re-launch.
- For known-noisy first-launch sequences, **drain popups in a loop**:
  ```bash
  for i in 1 2 3; do bin/ios-harness dismiss-popup --auto; done
  ```

## Error matrix

`ios-harness` always exits non-zero on failure and prints an error JSON like:

```json
{"ok": false, "error_code": "wda_unreachable", "message": "...", "fix": "..."}
```

Common `error_code` values you will see and how to react:

- `xcode_missing` — Xcode CLI tools or full Xcode missing. Run `xcode-select --install`, then re-run `doctor`. If full Xcode is needed, ask the user to install it from the App Store.
- `xcode_license` — License not accepted. Run `sudo xcodebuild -license accept`.
- `no_target` — No simulator booted, no device connected. Tell the user to boot a simulator (`xcrun simctl boot <name>` or open Simulator.app) or plug in their iPhone.
- `target_ambiguous` — Multiple devices matched. The error JSON includes a `candidates` list — ask the user which to use, then `use <udid>`.
- `device_not_trusted` — iPhone hasn't trusted this Mac. Tell the user: unlock the phone, plug it in, tap "Trust" when prompted.
- `developer_mode_off` — Developer Mode toggle is off on the iPhone. Settings → Privacy & Security → Developer Mode → On → restart phone.
- `team_id_missing` — No Apple Developer team configured in Xcode. Xcode → Settings → Accounts → sign in with Apple ID. Free Apple ID works for personal devices but rebuilds every 7 days.
- `wda_build_failed` — xcodebuild failed during WDA setup. Inspect `~/.ios-vibe-harness/logs/wda-build-<udid>.log`; common causes: keychain "Always Allow" not clicked, provisioning, or Developer Mode.
- `wda_codesign_dialog` — macOS keychain dialog blocked codesign (xcodebuild exit 70). Re-run `setup --force`. While it runs, watch your Mac screen for the keychain popup asking codesign for access and click **Always Allow**.
- `wda_session_stale` — WDA session expired. Auto-recovered; should never surface to you. If it does twice, run `setup --force`.
- `wda_unreachable` — WDA not responding. Three common causes:
  - **The runner was killed between tool calls.** This is the most common case in agent environments (Codex, Cursor, Claude Code) — the sandbox cleans up background processes when a tool invocation ends. Just re-run `ios-harness setup`; it's a ~5 s no-op once the build is cached. The skill detects this on every WDA-dependent verb (probe takes ~50 ms) and surfaces this code instead of letting it leak as a misleading `screenshot_failed` / `app_not_installed`.
  - **The iPhone is locked, asleep, or the USB tunnel reset.** Wake/unlock the phone; if still failing, replug USB, then `setup --force`.
  - **CoreDevice tunnel IP changed after iPhone reboot.** Run `ios-harness devices --wait 15` to confirm the new tunnel, then `setup --force`.
- `device_locked` — Action attempted while screen is locked. `button LOCK` to wake; ask user to unlock with Face ID / passcode if needed.
- `popup_blocking` — A modal was detected during a scan. Run `dismiss-popup --auto` first.
- `coordinate_oob` — Tap/swipe coords outside the device frame. Re-`screen-size`; verify your input is in points (not pixels).
- `app_not_installed` — `launch <bundleId>` for an app that's missing. `install <path>` first, or `apps` to find the right bundleId.
- `simctl_failed` — A `xcrun simctl` invocation failed. Look at the message; often the simulator must be `Booted` not `Shutdown`.
- `python_missing` — `python3` not on PATH. Should never happen on macOS ≥ 10.15. Tell the user to install Xcode CLI tools.
- `unknown_verb` / `usage` — Typo or wrong arguments. Run `ios-harness --help`.

## Context economy — keep your token budget tight

Every observation you make ends up in your conversation history. Without discipline a single test run can burn 50 K+ tokens just in scan/screenshot output. The CLI is tuned for AI-friendly defaults; **stay in those defaults unless you have a reason not to**.

### Hard rules

1. **Never default to `--inline` on screenshots**. The path on disk is enough — your follow-up reasoning only needs the path, the saved file is preserved, and a separate vision step (or the user's own viewer) can reopen it. If you really need the image inline (because no other tool is going to look at it), it ships as JPEG q60 @ 1/3 scale and is hard-capped at 200 KB. If you exceed that cap the response sets `inline_dropped: true` and you need to lower `--inline-quality` or `--inline-scale`. Do **not** raise the cap.
2. **Default to compact JSON**. `scan`, `describe`, `apps`, `logs`, and `screenshot` print compact one-line JSON. Use `--pretty` only when you (the AI) explicitly need to show output to the user.
3. `**scan` is capped at 30 elements; `describe` at 80**. If `truncated: true` appears, your query was too broad — add `--query "..."`, narrow `--region`, or raise `--limit` only as a last resort. Most useful interactions need 5–10 elements, not 30.
4. `**describe` is the heavyweight option**. Prefer `scan` (interactive elements only). Only use `describe` when you need a non-interactive element (e.g. a `StaticText` heading), and add `--at X,Y` to pinpoint instead of dumping the whole tree.
5. `**logs` defaults to 100 lines**. Use `--grep "pattern"` to filter before truncation; use `--follow` to write to disk without loading into context.
6. **Don't reload the same screen twice**. After a `tap` you usually want **either** a screenshot **or** a scan, not both. If you tapped onto a known-stable screen, a single `wait-for "<expected label>"` is cheaper than a screenshot.
7. **Drop fields by being specific**. `scan --query "Sign In"` returns 1 element. `scan` returns up to 30. The query form is roughly 30× cheaper.

### Output size guide (rough, busy screen)


| Command                                   | Default output             |
| ----------------------------------------- | -------------------------- |
| `screen-size`                             | ~40 bytes                  |
| `current`                                 | ~150 bytes                 |
| `devices` (1 device)                      | ~250 bytes                 |
| `tap` / `swipe` / `type` (success)        | ~80 bytes                  |
| `wait-for` (hit)                          | ~150 bytes                 |
| `dismiss-popup` (no popup)                | ~50 bytes                  |
| `dismiss-popup` (matched)                 | ~250 bytes                 |
| `scan` (compact, ~10 elements)            | ~1 KB                      |
| `scan` (compact, 30 elements capped)      | ~3 KB                      |
| `scan --pretty` (30 elements)             | ~10 KB                     |
| `describe` (compact, default)             | ~6 KB                      |
| `describe --nested --pretty`              | ~30 KB and up              |
| `screenshot` (no inline)                  | ~150 bytes                 |
| `screenshot --inline` (default JPEG q60)  | ~30–80 KB base64           |
| `screenshot --inline --inline-format png` | ~150–400 KB base64 — avoid |
| `logs` (100 lines)                        | ~5–15 KB                   |
| `apps --user`                             | ~1–3 KB                    |


### Fast patterns

```bash
# Cheapest UI observation: query for the one element you care about.
bin/ios-harness scan --query "Sign In" --limit 5

# When you need to know "is this screen the right one?" without dumping content:
bin/ios-harness wait-for "Welcome" --timeout 3s

# When you need a visual but don't want to spend 100 KB on inline:
bin/ios-harness screenshot --name step-1
# → returns {"path": "/path/to/step-1-...png"}
# Then optionally:
bin/ios-harness screenshot --name step-1 --inline --inline-quality 40 --inline-scale 4

# When the screen is messy and you want the full picture once:
bin/ios-harness describe --pretty --limit 80 > /tmp/full-screen.json
# inspect /tmp/full-screen.json — only load excerpts into context
```

### Anti-patterns

- `scan --pretty --verbose` on every step — wastes ~5× the tokens.
- `describe --nested` without `--at` — dumps every container, ~30 KB.
- `screenshot --inline` followed by another `scan` of the same screen — pick one.
- `logs --max 1000` — chunk into 100-line slices instead.

## Worked example — "Verify the login flow on my iPhone"

User request: "Test the login flow of my MyApp on my iPhone — make sure it accepts a real account, blocks a wrong password, and remembers the user across relaunches. Capture screenshots."

This is your playbook. Adapt the bundle ID, credentials, and field labels to the real app.

```bash
# 0. Sanity-check the host
bin/ios-harness doctor

# 1. Find the iPhone
bin/ios-harness devices
# → see the iPhone, copy its udid (let's call it $UDID)

# 2. Lock onto it & make sure WDA is up
bin/ios-harness use $UDID
bin/ios-harness setup
# → first time takes 1-3 min; subsequent: <2 s

# 3. Start an artifact session
bin/ios-harness session start login-flow --description "Login regression on iPhone X"

# 4. Make sure we start from a clean state.
# reset-privacy is simulator-only — on a real iPhone, uninstall+install
# is the only fully-reliable reset (and you'd add: bin/ios-harness uninstall ...).
bin/ios-harness reset-privacy com.example.myapp --service all 2>/dev/null || true
bin/ios-harness terminate com.example.myapp 2>/dev/null || true

# 5. Launch the app fresh
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable --timeout 8s
bin/ios-harness screenshot --name 01-launch
# Drain any first-run popups (notifications, tracking, etc.)
for i in 1 2 3; do bin/ios-harness dismiss-popup --auto; done

# 6. Find and tap the email field
bin/ios-harness wait-for "Email" --timeout 5s
bin/ios-harness tap-on "Email"
bin/ios-harness type "user@example.com"

# 7. Find and tap the password field, then type
bin/ios-harness tap-on "Password"
bin/ios-harness type "SecretPass123!"

# 8. Submit
bin/ios-harness screenshot --name 02-credentials-typed
bin/ios-harness tap-on "Sign In" --auto-popup

# 9. Wait for the home screen marker; capture
bin/ios-harness wait-for "Home" --timeout 10s
bin/ios-harness screenshot --name 03-logged-in
# At this point the AI inspects the screenshot/scan and confirms the login succeeded.

# 10. Negative case — wrong password
bin/ios-harness terminate com.example.myapp
bin/ios-harness reset-privacy com.example.myapp --service all 2>/dev/null || true
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable
bin/ios-harness tap-on "Email"
bin/ios-harness type "user@example.com"
bin/ios-harness tap-on "Password"
bin/ios-harness type "WrongPass!!"
bin/ios-harness tap-on "Sign In"
bin/ios-harness wait-for "Invalid" --timeout 6s   # error banner expected
bin/ios-harness screenshot --name 04-wrong-password

# 11. Persistence — relaunch should remember the (good) user
bin/ios-harness terminate com.example.myapp
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable
bin/ios-harness screenshot --name 05-relaunched

# 12. Pull logs around the test window for the report
bin/ios-harness logs --bundle com.example.myapp --since 5m > "$(bin/ios-harness session info --field path)/console.log"

# 13. Grab any crash reports
bin/ios-harness crashlog --bundle com.example.myapp --latest

# 14. Close the session and report
bin/ios-harness session stop
# → prints a path; share it with the user, plus an interpretation of the screenshots.
```

After running, you (the AI) summarize in plain English what each screenshot shows, whether the assertions held, and link the session zip.

A longer narrative version of this walkthrough lives at `examples/login-flow.md`.

## Anti-patterns to avoid

- **Do not** chain 5+ taps without a `screenshot` or `scan` in between. iOS animations + lazy loading will make your coordinates wrong.
- **Do not** tap by hard-coded coordinates from a previous run on a different device. Use `tap-on "<label>"` or `scan` for the current frame.
- **Do not** skip `setup` on a simulator. Both targets need WDA running; the cost on simulator is small (~30 s on first build, instant after).
- **Do not** assume an app is installed. Always either `install` it or check via `apps`.
- **Do not** forget to drain first-run popups. Even on a re-test, the first launch after a `reset-privacy` will re-prompt.
- **Do not** ignore `warning` fields in `scan` output — they often mean the element you queried is offscreen and you need to swipe.
- **Do not** keep `record` running across sessions — stop it before `session stop` or the file is incomplete.

## Reference docs

- `references/ARCHITECTURE.md` — how the skill is wired internally
- `references/TROUBLESHOOTING.md` — long-form fixes for every `error_code`
- `references/POPUP_CATALOG.md` — the popup pattern catalog
- `references/EXAMPLES.md` — more worked examples (onboarding, in-app purchase, push notifications)
- `references/ADVANCED.md` — video recording, status-bar override, parallel devices, CI tips

Read those on demand. SKILL.md is intentionally the only file you need to start.