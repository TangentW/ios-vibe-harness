# Advanced topics

Additional techniques for harness engineering: video, status bar, replay, CI, and debugging the skill itself.

## Video recording in CI

`record start` / `record stop` work on simulators in CI. Combine with `status-bar clean` for tidy output:

```bash
bin/ios-harness use "$SIM_UDID"
bin/ios-harness setup
bin/ios-harness session start ci-run
bin/ios-harness status-bar clean
bin/ios-harness record start --name run

# ... your test commands ...

bin/ios-harness record stop
bin/ios-harness session stop
# upload the session zip as a CI artifact
```

For physical devices, install FFmpeg (`brew install ffmpeg`) and run `setup`, then use the same recording/session commands (omit simulator-only `status-bar`). The harness reads WDA's MJPEG stream through the device tunnel and encodes a silent H.264 MP4 on the Mac: 10 fps, 1280 px long edge, fixed initial canvas with letterboxing on rotation. Existing WDA stream settings remain unchanged; custom lower source frame rates may yield repeated output frames. Recording starts only after an encoded frame arrives. Explicit stop, `session stop` and `end` wait for finalization. A `.mp4.json` sidecar records completion; stream failures cause stop/archive to fail rather than silently accepting a partial movie.

The MJPEG port defaults to 9100. Set `IOS_HARNESS_MJPEG_PORT` consistently for setup and recording if needed. The physical recording backend does not require CoreDevice screen-record capability or a full Appium server. Record around the flow being investigated; UI overhead depends on the device and screen content.

## Repro from a session transcript

`session/transcript.jsonl` records every observable action. To rebuild a quick narrative:

```bash
jq -r '.kind + " " + (.x|tostring) + "," + (.y|tostring)' \
  ~/.ios-vibe-harness/sessions/<id>/transcript.jsonl | head -50
```

Sample entries:

```json
{"ts": 1.7e9, "kind": "action.tap",  "x": 200, "y": 480, "duration": ""}
{"ts": 1.7e9, "kind": "popup.dismiss", "category": "permission_camera", "decision": "allow", "label": "OK"}
{"ts": 1.7e9, "kind": "action.swipe", "from": [200, 600], "to": [200, 200]}
{"ts": 1.7e9, "kind": "ui.scan", "region": "full", "query": null, "udid": "..."}
{"ts": 1.7e9, "kind": "screen.shot", "path": "/path/to/01-launch.png"}
```

You can hand the transcript to another agent (or replay it manually) — every coordinate and label is preserved.

A simple replay loop:

```bash
jq -c '.' transcript.jsonl | while read -r line; do
  kind=$(echo "$line" | jq -r .kind)
  case "$kind" in
    action.tap)
      x=$(echo "$line" | jq -r .x); y=$(echo "$line" | jq -r .y)
      bin/ios-harness tap "$x" "$y" ;;
    action.swipe)
      x1=$(echo "$line" | jq -r '.from[0]'); y1=$(echo "$line" | jq -r '.from[1]')
      x2=$(echo "$line" | jq -r '.to[0]');   y2=$(echo "$line" | jq -r '.to[1]')
      bin/ios-harness swipe "$x1" "$y1" "$x2" "$y2" ;;
    action.type)
      # text isn't captured (privacy) — stop and let the user type
      echo "REPLAY PAUSE: type action — handle manually"; break ;;
  esac
  sleep 0.4
done
```

(The transcript intentionally omits typed text content for privacy. If you need full reproducibility for a non-sensitive flow, log the text in your own scaffolding.)

## Talking to WDA directly with curl

The skill is just a thin wrapper around the WDA HTTP API. If you need a primitive that the skill doesn't expose:

```bash
BASE=$(python3 -c '
import json
d=json.load(open("'"$HOME"'/.ios-vibe-harness/state.json"))
udid=d["current_udid"]
if d.get("current_kind")=="simulator":
    print(f"http://127.0.0.1:8100")
else:
    print(f"http://{d[\"tunnel_\"+udid]}:8100")
')
curl -s "$BASE/status" | jq
```

Reference: [Appium WebDriverAgent commands](https://github.com/appium/WebDriverAgent/blob/master/Documentation/AvailableCommands.md).

## CI tips

1. **Don't rely on a clean simulator state across runs.** Boot fresh, install fresh, reset privacy. `xcrun simctl erase` between suites if needed.
2. **Set `IOS_HARNESS_HOME` to a clean tmp dir per job** so concurrent jobs don't fight over `state.json` or the WDA build. The first build on a fresh tmp will reclone WDA and rebuild — slow (~3 min). To keep WDA cached but state isolated, share `wda-build/` via a symlink:
  ```bash
   export IOS_HARNESS_HOME=/tmp/iharness-$JOB_ID
   mkdir -p "$IOS_HARNESS_HOME"
   ln -s ~/.ios-vibe-harness-cache/wda-build "$IOS_HARNESS_HOME/wda-build"
  ```
3. **Always `setup` after rebooting the simulator.** The WDA process is tied to the simulator boot.
4. **Capture the session zip on failure.** It's a complete forensic record.

## Debugging the skill itself

- Tail the WDA log:
  ```bash
  tail -f ~/.ios-vibe-harness/logs/wda-<udid>.log
  ```
- Re-run a verb with `bash -x` to see every shell call:
  ```bash
  bash -x bin/ios-harness scan --query "Sign In"
  ```
- Inspect the persisted state:
  ```bash
  cat ~/.ios-vibe-harness/state.json | python3 -m json.tool
  ```
- Force a fresh WDA session id (after a phone unlock or weirdness):
  ```bash
  rm ~/.ios-vibe-harness/run/wda-session-*.id
  ```
- Drop the cached tunnel IP after re-plugging USB:
  ```bash
  python3 - <<'PY'
  import json, os
  p = os.path.expanduser("~/.ios-vibe-harness/state.json")
  d = json.load(open(p))
  for k in [k for k in d if k.startswith("tunnel_")]: del d[k]
  json.dump(d, open(p,"w"), indent=2)
  PY
  ```

## Working around WDA limitations

- **Can't tap behind a system blur**: WDA can't always interact with elements on top of system blur (e.g. notification center). Pull down notification center via `swipe` then a small wait.
- **WDA loses input focus after a permission popup**: tap the field again before typing.
- `**type` is per-character on WDA**: a 100-char string takes ~1.5s. For known long strings, prefer pasting via the iOS share sheet or set the field's value via accessibility id (a future enhancement).

## Roadmap (good places to extend)

- **Find element by accessibility id**: WDA supports `POST /session/{sid}/element` with `{"using": "accessibility id", "value": ...}`. Add a `find <id>` verb that returns the rect without scanning the full source.
- **Geolocation injection**: `xcrun simctl location <udid> set <lat>,<lon>` for simulator; physical devices need a developer image and manual Xcode wiring.
- **Network conditioning**: simulator only, via `xcrun simctl status_bar` and Network Link Conditioner.
- **Biometric pass/fail**: `xcrun simctl io <udid> face-id` is not exposed; trigger via the Simulator menu or AppleScript.
- **Always-on popup watcher**: a daemonized `dismiss-popup --auto` running every 1s in a session, killed on `session stop`.

