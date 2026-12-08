# Examples

Worked playbooks for common iOS testing tasks. Each plays the AI's role: you'd run these step by step, observing screenshots/scan output between actions, and adjusting based on what you see.

> A login-flow walkthrough lives in [examples/login-flow.md](../examples/login-flow.md).

## 1. First-launch onboarding regression

Goal: make sure a freshly-installed app gets through onboarding without crashing, screenshot every screen, end on the home tab.

```bash
bin/ios-harness devices
bin/ios-harness use <simulator-udid>
bin/ios-harness setup

bin/ios-harness session start onboarding-regression \
  --description "First-launch sanity for v$(date +%Y%m%d)"

# Only for a disposable test installation whose data may be erased
bin/ios-harness terminate com.example.myapp
bin/ios-harness reset-privacy com.example.myapp --service all  # simulator only
bin/ios-harness uninstall com.example.myapp
bin/ios-harness install ./build/Debug-iphonesimulator/MyApp.app

bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable --timeout 10s

step=1
while :; do
  bin/ios-harness screenshot --name "step-$step"
  # Always drain popups before scanning so coords are stable
  bin/ios-harness dismiss-popup --auto >/dev/null

  # Get the screen state for the AI to reason about
  bin/ios-harness scan > /tmp/scan.json
  # ...AI inspects /tmp/scan.json, picks the right next action...
  # If we see "Continue" / "Next" / "Get Started", tap it; otherwise stop.
  next_label=$(python3 -c '
import json
d=json.load(open("/tmp/scan.json"))
for e in d["elements"]:
    for f in ("label","name","value"):
        v=(e.get(f) or "").strip()
        if v in {"Continue","Next","Get Started","Done"}:
            print(v); break
    else: continue
    break
')
  [[ -z "$next_label" ]] && break

  bin/ios-harness tap-on "$next_label" --auto-popup
  bin/ios-harness wait-for-stable --timeout 6s
  step=$((step+1))
done

# Capture any crash reports just in case
bin/ios-harness crashlog --bundle com.example.myapp --all || true

bin/ios-harness session stop
```

Robustness notes:

- Each loop iteration screenshots first, then dismisses popups, then scans, then acts. That ordering is deliberate: a popup can hide a button, and scanning before dismissing wastes a roundtrip on stale data.
- The "next button" heuristic is intentionally narrow. Real onboarding loops often have unique labels per screen — once the AI has the screenshots it can reason them through.

## 2. Camera-permission deny path

Goal: confirm the app handles a "Don't Allow" on the camera prompt without crashing.

```bash
bin/ios-harness session start camera-deny

bin/ios-harness terminate com.example.myapp
bin/ios-harness reset-privacy com.example.myapp --service camera

bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable --timeout 8s

# Drive the app to the screen that needs the camera
bin/ios-harness tap-on "Scan Receipt"
bin/ios-harness wait-for "would like to access the camera" --timeout 5s

# Deny — overriding the auto policy
bin/ios-harness dismiss-popup --deny

# Verify the app shows its fallback UI, not a crash
bin/ios-harness wait-for-stable --timeout 4s
bin/ios-harness screenshot --name camera-denied-fallback
bin/ios-harness scan --query "Enable Camera"   # expect helpful retry CTA

bin/ios-harness session stop
```

## 3. Deep-link smoke test

Goal: open the app via a custom URL scheme, verify the routed screen.

```bash
bin/ios-harness session start deeplink

bin/ios-harness openurl "myapp://order/12345"
bin/ios-harness wait-for "Order #12345" --timeout 6s
bin/ios-harness screenshot --name routed

bin/ios-harness session stop
```

If the OS shows a "Open in MyApp?" prompt the first time:

```bash
bin/ios-harness openurl "myapp://order/12345"
bin/ios-harness dismiss-popup --auto    # taps "Open"
bin/ios-harness wait-for "Order #12345" --timeout 6s
```

## 4. Long scroll to find an element

Goal: locate an item that's far down a list.

```bash
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for-stable

# Try a quick scan first
bin/ios-harness scan --query "Settings" > /tmp/scan.json
# If the JSON has a `warning` mentioning off-screen, scroll until found.
for i in 1 2 3 4 5; do
  found=$(python3 -c '
import json
d=json.load(open("/tmp/scan.json"))
print("yes" if d.get("elements") and not d.get("warning") else "no")
')
  [[ "$found" == "yes" ]] && break
  bin/ios-harness swipe up
  sleep 0.5
  bin/ios-harness scan --query "Settings" > /tmp/scan.json
done

bin/ios-harness tap-on "Settings"
```

## 5. Capturing console logs around a known incident

Goal: when the app crashes, grab the log slice that explains why.

```bash
# Tail the app log into the session
bin/ios-harness logs --bundle com.example.myapp --follow

# ... do flaky thing ...
bin/ios-harness tap-on "Sync Now"

# After repro
bin/ios-harness crashlog --latest
bin/ios-harness session stop         # stops its follower before creating the ZIP
# Both the console log and the .ips crash report end up in the session folder.
```

## 6. Recording a demo video

```bash
bin/ios-harness use auto
bin/ios-harness session start demo
bin/ios-harness status-bar clean      # 9:41 / 100% / wifi — clean for demo
bin/ios-harness record start --name flow

# perform the demo flow ...
bin/ios-harness launch com.example.myapp
bin/ios-harness tap-on "Get Started"
# ...

bin/ios-harness record stop
bin/ios-harness status-bar reset
bin/ios-harness session stop
```

The `.mp4` is in the session folder.

## 7. Parallelizing across two simulators

The skill is single-target by default, but you can drive two simulators by passing `--udid` on every call and using a different `IOS_HARNESS_HOME` to avoid clobbering each other's WDA state:

```bash
SIM_A_UDID=...
SIM_B_UDID=...

IOS_HARNESS_HOME=$HOME/.ios-vibe-harness/A bin/ios-harness use "$SIM_A_UDID" &
IOS_HARNESS_HOME=$HOME/.ios-vibe-harness/B bin/ios-harness use "$SIM_B_UDID" &
wait

# Drive A and B in parallel:
IOS_HARNESS_HOME=$HOME/.ios-vibe-harness/A IOS_HARNESS_WDA_PORT=8100 bin/ios-harness setup &
IOS_HARNESS_HOME=$HOME/.ios-vibe-harness/B IOS_HARNESS_WDA_PORT=8101 bin/ios-harness setup &
wait
```

Each `IOS_HARNESS_HOME` gets its own WDA build, sessions, and tunnels. Use distinct `IOS_HARNESS_WDA_PORT` values for simultaneous simulators and keep each value on subsequent commands. Physical devices have separate tunnel addresses.