# Troubleshooting

Long-form fixes for every `error_code` the harness can emit.

## Inspecting a failure

`bin/ios-harness <verb>` always:

1. Exits non-zero on failure.
2. Writes a JSON body to stdout: `{"ok": false, "error_code": "<code>", "message": "...", "fix": "..."}`.
3. Optionally writes context to stderr (timestamp + level + message).

Pipe stdout through `python3 -c 'import json,sys; print(json.load(sys.stdin))'` (or `jq`) for pretty output.

WDA build output is at `~/.ios-vibe-harness/logs/wda-build-<udid>.log` — usually the most useful file when setup fails.

## error codes A–Z

### `app_list_failed`

You ran `apps` against a physical device and devicectl failed. On Xcode <15 there is no public way to enumerate apps on real devices. Update Xcode, or pass a `bundleId` to `launch` directly.

### `app_not_installed`

`launch <bundleId>` was called for a missing app. Run `apps --user` to see what's installed, then either fix the bundle id or `install` the app.

### `coordinate_oob`

A `tap` / `swipe` was given coordinates outside the device frame. WDA expects **points** (logical pixels), not raw pixels. Run `screen-size` first; e.g. for an iPhone 16 Pro the valid range is x∈[0,402] y∈[0,874].

### `device_locked`

Most actions need an unlocked phone. Run `button LOCK` to wake; if Face ID / passcode is required, the test user has to unlock manually.

### `device_log_unavailable`

Streaming logs from a physical iPhone needs `idevicesyslog`. Install it via `brew install --HEAD libimobiledevice`. Alternatively, open `Console.app` on the Mac and pick the iPhone in the sidebar.

### `device_not_trusted`

The iPhone has not paired with this Mac. Plug in via USB, unlock, and tap **Trust** when the iPhone prompts. If the prompt never appears, unplug and replug — sometimes the prompt is on the lock screen, swipe up to dismiss the camera/widgets first.

### `developer_mode_off`

Settings → Privacy & Security → Developer Mode → On → restart the iPhone. Developer Mode is required for installing the WDA test bundle.

### `host_unsupported`

You're running on something other than macOS. The harness needs `xcrun`, which only ships with Xcode on macOS. There is no plan to port to Linux / Windows.

### `install_failed`

Installation refused. Common causes:

- `.app` is built for the wrong simulator architecture (e.g. arm64 sim vs. arm64 device).
- `.ipa` is signed for a development team you're not part of.
- Free Apple ID profile expired (refresh by opening Xcode and re-signing).

### `install_path_missing`

The path you passed to `install` doesn't exist on disk.

### `no_session`

You ran `session stop` / `session info` without an active session. Use `session start <name>` first.

### `no_target`

No simulator booted, no device connected. `bin/ios-harness devices` to see what's available, then `use <udid>` (or `use auto` if there's exactly one).

### `popup_blocking`

A modal was detected during a UI scan. Run `dismiss-popup --auto` once before retrying. If the popup keeps coming back, run `reset-privacy <bundleId>` and reinstall the app.

### `privacy_reset_failed`

`xcrun simctl privacy reset` rejected the service name. Valid service names: `all`, `location`, `camera`, `microphone`, `photos`, `contacts`, `calendar`, `reminders`, `motion`, `media-library`, `tracking`, `user-tracking`. Older Xcode supports a smaller subset.

### `privacy_reset_unsupported_device`

Apple does not expose privacy reset via CLI on physical devices. Workaround: `uninstall` then `install` the app.

### `python_missing`

`python3` not on PATH. Run `xcode-select --install`.

### `record_already_running`

A `record start` is already active. Run `record stop` first.

### `record_unsupported_device`

Screen recording on physical iPhone is not exposed by WDA. Use QuickTime Player (File → New Movie Recording → camera dropdown → your iPhone) for now.

### `screenshot_failed`

The device responded but no PNG bytes came back. On simulator: ensure it's `Booted`. On device: run `setup` (and unlock the phone). If you see this consistently, kill the WDA process (`bin/ios-harness end`) and run `setup --force`.

### `simctl_failed`

A `xcrun simctl` invocation failed. Read the message; the most common cause is a `Shutdown` simulator — call `xcrun simctl boot <udid>` or open Simulator.app and pick the device.

### `target_ambiguous`

More than one device candidate matched. The error JSON includes a `candidates` list; tell the user to pick one and call `use <udid>`.

### `team_id_missing`

`setup` could not find an Apple Developer team in Xcode. Open Xcode → Settings → Accounts → sign in. Free Apple ID is fine for personal devices but the WDA cert expires every 7 days and needs a re-build.

### `unknown_verb`

Typo. Run `ios-harness --help`.

### `usage`

A command was given the wrong arguments. The `message` field tells you what was missing.

### `wait_stable_timeout`

`wait-for-stable` ran out of patience. Either the screen is genuinely never stable (animation loop), or the threshold is too tight. Increase `--timeout`.

### `wait_timeout`

`wait-for "<query>"` could not find the element. Possible causes:

1. The element is below the fold — `swipe up` to scroll, then re-`wait-for`.
2. The label is different from what you queried — run `screenshot` and read the actual UI.
3. A popup is blocking the screen — run `dismiss-popup --auto` first.
4. The app crashed — run `screenshot` and `crashlog --latest`.

### `wda_build_failed`

Generic xcodebuild failure during WDA setup. Inspect `~/.ios-vibe-harness/logs/wda-build-<udid>.log` and look for:

- "No signing certificate" → `team_id_missing` or expired cert.
- "Developer Mode" → `developer_mode_off`.
- "Trust This Computer" → `device_not_trusted`.
- "code object is not signed at all" → `wda_codesign_dialog`.
- "Bundle Identifier ... is not available" → `wda_bundle_unavailable` (see below).

### `wda_bundle_unavailable`

The bundle id we tried to register (`<prefix>.<team_id>.WebDriverAgentRunner`) is already registered to a different Apple Developer team — usually because someone shared a Mac with the same prefix earlier, or you already used it on another team. Override the prefix:

```bash
export IOS_HARNESS_WDA_BUNDLE_PREFIX="dev.your-name-or-org"
bin/ios-harness setup --force
```

Or pin the full bundle id:

```bash
export IOS_HARNESS_WDA_BUNDLE_ID="dev.your-name-or-org.WebDriverAgentRunner"
bin/ios-harness setup --force
```

Background: the upstream WebDriverAgent project hard-codes `com.facebook.WebDriverAgentRunner` in its `.pbxproj`. That bundle-id namespace is owned by Facebook's Apple Developer team, so any other team — including every personal/free Apple ID — cannot register or sign it. The skill rewrites the bundle id at build time to a namespace under your team (`com.iosharness.<team_id>.WebDriverAgentRunner` by default). If even that namespace collides, override the prefix to anything unique.

### `wda_clone_failed`

`git clone` of WebDriverAgent failed. Check internet; or set `IOS_HARNESS_WDA_REPO` to a mirror.

### `wda_codesign_dialog`

macOS keychain blocked codesign mid-build (xcodebuild exits 70). Run `setup --force` again. While it runs, watch the Mac screen for a popup asking codesign to access your signing certificate. **Click "Always Allow"** — clicking just "Allow" won't persist and the dialog will reappear next time.

### `wda_http_error`

WDA returned an HTTP error other than a stale session. Look at the `message` field for the WDA description. If it says "Element doesn't exist", re-scan first.

### `wda_process_died`

The WDA xcodebuild process exited unexpectedly. Tail `~/.ios-vibe-harness/logs/wda-<udid>.log`. Common cause: the iPhone went to sleep — wake it and run `setup --force`.

### `wda_ui_automation_disabled`

**Symptom in the runtime log** (`~/.ios-vibe-harness/logs/wda-<udid>.log`):

```
[DTXConnection] Connection peer refused channel request for "dtxproxy:XCTestDriverInterface:XCTestManager_IDEInterface"
[Default] Exiting due to IDE disconnection.
The test runner exited with code 74 before establishing connection.
```

WDA installs fine, the icon appears on the Home Screen, the developer certificate is trusted (Developer Mode handles this), and the app even launches briefly — but XCTest framework inside the runner is blocked from opening its DTX orchestration channel back to xcodebuild and the runner exits before binding port 8100.

This error code is misleading-by-design: the original primary cause was a missing UI-Automation toggle, but on iOS 17.4+ (and especially iOS 18 / iOS 26) the same exit-74 / DTX-refused symptom can come from several different root causes. Walk through them in order — each is no-cost.

#### Cause 1: "Enable UI Automation" toggle is off

Apple gates UI automation behind a per-device toggle that **Developer Mode does not auto-enable**. It defaults to off, can't be detected from the Mac side, and is the easiest miss.

Fix (one-time per device):

1. Make sure Developer Mode is on (Settings → Privacy & Security → Developer Mode → On).
2. Settings → **Developer** (only appears after Developer Mode is on, near the bottom of Settings) → toggle **Enable UI Automation** ON.
3. Re-run `bin/ios-harness setup`.

#### Cause 2: stuck CoreDevice / XCTest daemon state on the iPhone

iOS keeps a long-lived `CoreDevice` daemon and various XCTest-related background services. On iOS 17.4+ and especially iOS 18 / iOS 26 these daemons sometimes get into a state where DTX channels can't be established for **any** test runner, no matter what your Mac does. The fix is server-side, on the phone: a hard reboot.

Fix:

1. Hold side + volume on the iPhone → slide to power off → wait 5 s → power on → unlock.
2. Wait ~10 s for CoreDevice tunnel to come back: `bin/ios-harness devices --wait 15`.
3. `bin/ios-harness setup --force` (`--force` because the cached build is fine but we want a clean state).

This empirically fixes a meaningful share of stubborn DTX failures and costs nothing.

#### Cause 3: launch services hasn't registered the new app yet

Less common. On a freshly-installed runner, iOS occasionally needs the user to physically open the app once before allowing programmatic launches.

Fix:

1. On the iPhone Home Screen, tap the **WebDriverAgentRunner** icon. It will flash and immediately close — expected.
2. Re-run `bin/ios-harness setup`.

#### Cause 4: untrusted developer certificate (paid teams only, fresh cert)

For a free / personal Apple ID, Developer Mode auto-trusts the cert and you'll never see the "Untrusted Developer" prompt. For paid teams deploying a brand-new signing identity to a brand-new device, you may have to:

1. Settings → General → VPN & Device Management → tap the developer profile (`Apple Development: <your email>`) → Trust → confirm.
2. Re-run `bin/ios-harness setup`.

#### Cause 5: USB tunnel renegotiation

Symptom: log also contains `Failed to load provisioning paramter list ... No provider was found` near the DTX failure (note: that warning is benign on its own — only suspicious in combination with the DTX failure).

Fix: unplug USB → 5 s → replug → `bin/ios-harness devices --wait 15` → `bin/ios-harness setup --force`.

#### Last resort: fall back to the simulator

If you have walked through Causes 1–5 and `setup` still fails, you've likely hit the iOS 26 + Xcode 26 + iPhone-17 XCTest infrastructure regression. Apple's CLI test-launch path is genuinely unstable on this combination right now. The simulator path is unaffected — boot a simulator with a matching iOS version and run your tests there. Real hardware only matters for camera/sensors, Apple Pay, real push, Bluetooth/NFC, or genuine performance profiling; for most behavior verification the simulator gives you the same answers faster and more reliably.

#### Free Apple ID caveat

Free certs expire every 7 days. After that, the symptom is usually `wda_provisioning` (build-time) rather than this code (runtime). Re-running `setup --force` re-signs.

### `wda_runner_untrusted` (deprecated alias)

Older log format. Same root causes as `wda_ui_automation_disabled` above.

### `wda_provisioning`

Signing/provisioning failed mid-build. Open Xcode → Settings → Accounts → ensure your Apple ID is signed in and the team has a valid signing certificate.

### `wda_session_create_failed`

WDA refused to create a new session. Usually means WDA is up but the device is locked or in a state where XCUITest can't take over. Unlock the phone, re-run `setup --force`.

### `wda_session_stale`

Internal — auto-recovered. You should never see this surface to the AI; the inner retry hides it.

### `wda_unreachable`

WDA HTTP did not respond:

- Physical device: tunnel IP could not be resolved (no CoreDevice tunnel). Re-plug USB, unlock, run `setup --force`.
- Simulator: the simulator may have shut down. Re-boot it, then `setup --force`.
- Either: the phone went to sleep mid-test. Wake it (`button LOCK` to flash the display), re-run.

### `xcode_license`

Run `sudo xcodebuild -license accept`.

### `xcode_missing`

Install the full Xcode (App Store, ~10 GB). The Xcode Command-Line-Tools alone aren't enough for WDA — WDA is a full XCUITest target.

## Codex sandbox blocks devicectl (empty `physical: []` even when plugged in)

**Symptom**: `bin/ios-harness devices` returns `{"physical": [], "simulators": []}` when invoked from Codex, but the same command works fine from a regular terminal or another agent.

**Root cause**: macOS Seatbelt sandbox. Codex spawns shell commands inside a sandbox profile (default `workspace-write`). That profile permits filesystem reads/writes inside the project but **denies arbitrary XPC connections**. `xcrun devicectl` reaches the iPhone by talking XPC to `com.apple.CoreDevice.CoreDeviceService`; under the sandbox that XPC handshake silently fails and devicectl returns an empty device list with exit code 0. No error is surfaced because devicectl itself thinks "no devices are visible" rather than "I was blocked".

**Why the same command works in a normal terminal**: there's no Seatbelt profile around the Terminal/iTerm process. `xcrun simctl` / `xctrace` / `system_profiler` all behave the same way — they appear to "work" but return nothing.

**Fix (recommended)**: add a single line to the top of `~/.codex/config.toml`, before any `[projects.*]` block:

```toml
sandbox_mode = "danger-full-access"
```

Restart your Codex session and re-run `bin/ios-harness devices`. The iPhone should now appear with its UDID, USB connection state, Developer Mode flag, and CoreDevice tunnel IP.

**Per-project alternative (more conservative)**: if you don't want to globally bypass the sandbox, you can set it only when working inside this skill folder:

```toml
[projects."/path/to/ios-vibe-harness"]
trust_level = "trusted"
sandbox_mode = "danger-full-access"
```

But note: when the skill is symlinked into `~/.codex/skills/`, Codex may identify the working project as wherever the *user's* current cwd is, not the skill folder. The global setting is the only reliable one.

**Sanity test**: in a Codex session, run `xcrun devicectl list devices --json-output /dev/stdout 2>&1 | tail -20`. Compare with a regular terminal. If they differ, sandbox is the culprit.

**Why the skill can't fix this internally**: the sandbox is enforced by macOS one level up from any process the skill spawns. We cannot escape it from inside a child shell. The only fix is the parent (Codex) lifting the restriction.

## Recovery cookbook

**WDA gets stuck after USB sleep**:

```bash
bin/ios-harness end --udid <udid>
bin/ios-harness setup --udid <udid> --force
```

**Need to re-trigger first-time permission popups for a regression test**:

```bash
bin/ios-harness terminate <bundleId>
bin/ios-harness reset-privacy <bundleId> --service all
bin/ios-harness launch <bundleId>
```

**Test session feels broken / coords drift / popups won't go away**:

```bash
bin/ios-harness end
rm -rf ~/.ios-vibe-harness/run ~/.ios-vibe-harness/state.json
bin/ios-harness use auto
bin/ios-harness setup
# fresh state
```

**Need to hard-reset everything (delete WDA build cache)**:

```bash
bin/ios-harness end
rm -rf ~/.ios-vibe-harness
# next setup will re-clone + rebuild WDA from scratch (slow ~3-5 min)
```

