# Walkthrough: login flow regression on iPhone

A long-form companion to the abbreviated case study in `SKILL.md`. Read this if you're new to driving real iOS hardware from a CLI.

## The scenario

Product manager files a ticket: "Make sure login on the iPhone still works — happy path, wrong password, persistence across relaunch. Capture screenshots."

You — the AI — own the test. You'll:

1. Verify the host can reach the iPhone.
2. Build/install WebDriverAgent (one-time).
3. Cold-launch the app from a clean state.
4. Drive three scenarios: success, failure, persistence.
5. Hand the user a session folder with screenshots, logs, and (if any) a crash report.

## Step-by-step narrative

### 0. Pre-flight

```bash
bin/ios-harness doctor
```

Read every check. Specifically:

- `xcode_path` and `xcodebuild` must pass — or the user has not installed full Xcode.
- `team_id` must pass — without it WDA cannot sign for a physical device.
- `connected_devices: 0` is a red flag — tell the user to plug in the iPhone, unlock, and tap Trust. After fix, re-run doctor.

### 1. Discovery

```bash
bin/ios-harness devices
```

Look for an entry under `physical` with `developer_mode: true`. If `developer_mode: false`, stop and tell the user to enable Developer Mode (Settings → Privacy & Security → Developer Mode → On → restart).

### 2. Lock onto the iPhone

```bash
bin/ios-harness use <udid>
```

Or, when there's exactly one device candidate, `bin/ios-harness use auto`.

### 3. WebDriverAgent setup

```bash
bin/ios-harness setup
```

Tell the user: "I'm building WebDriverAgent on your iPhone. This takes 3-5 minutes the first time. **Watch your Mac screen** — when a keychain dialog appears asking codesign for access to your signing certificate, click **'Always Allow'**. If you miss it the build fails with code 70."

If `setup` returns `wda_codesign_dialog`, ask the user to retry and watch for the dialog. A second attempt almost always succeeds because the keychain remembers the choice.

After success, `setup` prints `{"ok": true, "status": "ready", ...}`. The iPhone screen will briefly flicker as the WDA test runner launches — this is normal.

### 4. Start a session

```bash
bin/ios-harness session start login-flow --description "Login regression $(date +%F)"
```

All subsequent screenshots, logs, and the action transcript get written under that folder. At session-stop the folder is also zipped for easy sharing.

### 5. Reset state for repeatability

```bash
bin/ios-harness terminate com.example.myapp 2>/dev/null || true
# 'reset-privacy' only works on simulator; on a physical device, uninstall+install
# is the only fully reliable reset.
bin/ios-harness reset-privacy com.example.myapp --service all 2>/dev/null || true
```

For physical devices, a true cold state requires uninstall+install:

```bash
bin/ios-harness uninstall com.example.myapp 2>/dev/null || true
bin/ios-harness install /path/to/MyApp.ipa
```

### 6. Happy path

```bash
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable --timeout 8s
bin/ios-harness screenshot --name 01-launch
```

Look at the screenshot. If you see a notifications-permission dialog, drain it:

```bash
bin/ios-harness dismiss-popup --auto
```

Repeat the dismiss/screenshot/scan loop until the app's actual login UI is visible.

```bash
bin/ios-harness wait-for "Email" --timeout 5s
bin/ios-harness tap-on "Email"
bin/ios-harness type "user@example.com"

bin/ios-harness tap-on "Password"
bin/ios-harness type "SecretPass123!"

bin/ios-harness screenshot --name 02-credentials-typed
bin/ios-harness tap-on "Sign In" --auto-popup

# Wait for the post-login marker
bin/ios-harness wait-for "Home" --timeout 10s
bin/ios-harness screenshot --name 03-logged-in
```

Read `03-logged-in.png`: does it show the home screen, an error banner, or a stuck spinner? Adjust your assertions accordingly. If you see an error banner, that's a real bug — log it and continue with the negative path.

### 7. Negative path

```bash
bin/ios-harness terminate com.example.myapp
bin/ios-harness reset-privacy com.example.myapp --service all 2>/dev/null || true
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable

bin/ios-harness tap-on "Email"
bin/ios-harness type "user@example.com"
bin/ios-harness tap-on "Password"
bin/ios-harness type "ObviouslyWrong!"
bin/ios-harness tap-on "Sign In"

# Expect an error
bin/ios-harness wait-for "Invalid" --timeout 6s
bin/ios-harness screenshot --name 04-wrong-password
```

If `wait-for "Invalid"` times out, the app may show its error with a different label ("Wrong password", "Login failed", etc.). Run `screenshot` + `scan` to read the actual UI, then either retry the wait with the correct label or report that the error label changed.

### 8. Persistence

```bash
bin/ios-harness terminate com.example.myapp
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable

bin/ios-harness screenshot --name 05-relaunched
bin/ios-harness scan --query "Home" > /tmp/scan.json
# inspect /tmp/scan.json — if "Home" is visible immediately, persistence works
```

### 9. Logs and crash reports

```bash
bin/ios-harness logs --bundle com.example.myapp --since 5m \
  > "$(bin/ios-harness session info --field path)/console.log"

bin/ios-harness crashlog --bundle com.example.myapp --all || true
```

(The `--bundle` filter on `logs` only works on simulator. On a physical iPhone, the `idevicesyslog` integration will collect the whole device log — grep your bundleId out of the result.)

### 10. Close out

```bash
bin/ios-harness session stop
```

The CLI prints the session folder path and a zip path. Hand both to the user, plus a short interpretation:

> "Tested login on iPhone X. **Happy path:** PASS — saw 'Home' tab after sign-in (screenshot 03). **Wrong password:** PASS — saw 'Invalid email or password' banner within 2s (screenshot 04). **Persistence:** PASS — relaunch landed on Home directly (screenshot 05). No crash logs collected. Full evidence at `~/.ios-vibe-harness/sessions/20260420-101530-login-flow.zip`."

## What can go wrong, and how the AI should react


| Symptom                                        | Likely cause                                          | Recovery                                                                                                      |
| ---------------------------------------------- | ----------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| `setup` returns `wda_codesign_dialog`          | Missed the keychain "Always Allow" dialog             | Retry `setup --force`, ask user to watch for the dialog                                                       |
| `setup` returns `developer_mode_off`           | Toggle is off on iPhone                               | Walk user through Settings → Privacy & Security → Developer Mode                                              |
| `setup` returns `device_not_trusted`           | Pairing prompt missed                                 | Unplug, replug, unlock phone, tap Trust                                                                       |
| `wait-for "Email"` times out                   | App may be in a non-login state, or a popup blocks UI | Run `screenshot` + `dismiss-popup --auto` and retry                                                           |
| Login succeeds but `wait-for "Home"` times out | Home label may differ; or login is slow               | Read screenshot for actual label; increase timeout                                                            |
| Wrong-password test silently logs in           | App accepted any password — real bug!                 | Capture screenshot, file with logs                                                                            |
| App crashes mid-test                           | XPC service died                                      | `crashlog --latest` to capture, screenshot the empty Springboard, retry once                                  |
| Auto-popup tapped wrong button                 | Rule mis-classified this prompt                       | Re-run with `--allow` or `--deny` explicitly; consider adding a more-specific rule to `data/popup_rules.json` |


## Debug tips for hairy cases

- If a tap doesn't land, the simulator/iPhone may have been swapped to landscape. `describe --nested` will show negative coordinates or odd frames.
- If two consecutive `scan` results differ wildly, an animation is in progress. Insert `wait-for-stable` between observation and action.
- If WDA suddenly goes unreachable mid-test, the phone went to sleep. `button LOCK` then `setup --force`.
- If a previous session's WDA is still installed but acting weird, `bin/ios-harness end` then `setup --force`.

