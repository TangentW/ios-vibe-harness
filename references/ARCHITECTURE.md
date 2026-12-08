# Architecture

This is the internal design of `ios-vibe-harness`. Read this only if you're debugging the skill or extending it.

## Why no MCP server

Most existing iOS automation tooling ships as a separate process that the AI agent talks to via a protocol — JSON-RPC, MCP, or HTTP. That has two problems for skill users:

1. **Configuration burden**: the user installs an npm or Python package, then per-agent (Cursor, Codex, Claude Code) edits a JSON/TOML file to register it. Easy to get wrong, hard to debug.
2. **State opacity**: when the bridge process crashes or hangs, the AI sees a stuck request, not a fixable error. Diagnosis is slow.

Skills run as plain shell commands the AI invokes directly. There's no daemon to misconfigure, no persistent state outside `~/.ios-vibe-harness/`, and every error becomes a structured JSON the AI can reason about. The trade-off: each command pays the WDA-HTTP round-trip cost. Latency depends on the UI snapshot and device. The Python UI helper combines transport, parsing, matching and polling within one process; repeated scan queries share one source snapshot.

## Component diagram

```
                 +-----------------------------+
                 |   AI agent (Cursor/Codex/   |
                 |     Claude Code shell)      |
                 +--------------+--------------+
                                | invokes
                                v
                 +-----------------------------+
                 |     bin/ios-harness         |   bash dispatcher
                 +--------------+--------------+
                                | exec
                                v
              +-----------------+------------------+
              |     lib/*.sh per-verb modules      |
              |  (preflight, device, wda, ui,      |
              |   action, screen, app, popup,      |
              |   log, privacy, session)           |
              +---+-----+-------------+------------+
                  |     |             |
         python   |     | curl/HTTP   | xcrun simctl
         stdlib   |     |             | xcrun devicectl
                  v     v             v
          +-------+-+ +-+----------+ +-+--------------+
          |python/  | |WebDriver-  | |   macOS host   |
          |*.py     | |Agent on    | |   Xcode tools  |
          |(parse,  | |sim/device  | +----------------+
          |match,   | +-----+------+
          |httpc)   |       |
          +---------+       |
                            v
                +-----------+-----------+
                | iPhone or simulator   |
                +-----------------------+
```

## Why WebDriverAgent

WebDriverAgent (WDA) is the XCUITest-based HTTP server maintained by the Appium project. It's the de-facto standard for driving iOS UI from outside the device. Pros:

- Same vocabulary works on simulator and physical iPhone (we run it as an XCUITest target against either destination).
- Mature support for taps, swipes, key events, accessibility tree, screenshots, app activation.
- HTTP/JSON wire protocol — easy to debug with `curl`.
- Open-source, no proprietary cloud dependency.

## Design choices in this skill

- **Bash + Python 3 stdlib only**: zero install. No npm, no pip, no daemon. The AI talks to a single CLI dispatcher (`bin/ios-harness`) and reads structured JSON back.
- **One protocol for both targets**: simulator and physical iPhone both run WDA as an XCUITest target. Means a single action vocabulary (`/session/{sid}/actions`, `/wda/keys`, etc.) instead of two. The trade-off is that first-time WDA build on a real device takes 3–5 minutes; we cache it under `~/.ios-vibe-harness/wda-build/` and reuse it forever.
- **First-class popup catalog**: `data/popup_rules.json` knows 20+ system dialogs (permissions, ATT, "Trust This Computer", iOS update banners, rate-app prompts, etc.). After every potentially-permission-triggering tap the AI can call `dismiss-popup --auto` and get a defensible default action with an audit trail.
- **Wait primitives over `sleep`**: `wait-for "<label>"` polls until an element appears; `wait-for-stable` waits until two snapshots match. Both are dramatically more reliable than fixed sleeps under animation/network jitter.
- **Session artifacts by default**: every screenshot, log, and decision lands in a per-session folder with a `transcript.jsonl`. `session stop` zips it for sharing.
- **Compact JSON output by default**: token-economical for AI consumers — `--pretty` is opt-in, `--limit` caps element counts, redundant fields are stripped.
- **Stale-session recovery**: on a 404 "Session does not exist" from WDA, `python/wda_request.py` deletes the cached session id, creates a fresh one, and retries the request once. This hides one of the most common transient failures.
- **Pre-warm the keychain dialog**: before the long `xcodebuild build-for-testing`, run a no-op `codesign` to surface the macOS "allow access to signing certificate" prompt early. Otherwise the dialog appears mid-build and a missed click breaks the build with exit code 70.

## State on disk

Everything mutable lives under `$HOME/.ios-vibe-harness/`:

```
~/.ios-vibe-harness/
├── state.json                      # current_udid / kind / session_path / tunnel_<udid>
├── run/
│   ├── wda-<udid>.pid              # pid of background xcodebuild test
│   ├── wda-session-<udid>.id       # WDA session id (auto-recovered when stale)
│   ├── record-<udid>.pid|.path
│   └── log-stream-<udid>.pid
├── logs/
│   ├── wda-<udid>.log              # xcodebuild stdout/stderr
│   └── wda-build-<udid>.log
├── wda-build/
│   └── WebDriverAgent/             # cloned source + DerivedData (built once)
├── sessions/
│   └── 20260420-101530-login-flow/
│       ├── meta.json
│       ├── transcript.jsonl        # one event per line
│       ├── 01-launch.png
│       ├── 02-credentials-typed.png
│       ├── ...
│       ├── console.log
│       └── crashlogs/
└── screenshots/                    # when no session is active
```

The skill is single-user, single-host. Two concurrent agents on the same Mac will fight over `state.json` and the WDA process; if you need that, run each agent in a separate `IOS_HARNESS_HOME` (env var override).

## How requests flow

A typical `tap-on "Sign In"`:

1. `bin/ios-harness tap-on "Sign In"` → exec `lib/action.sh tap-on "Sign In"`.
2. `tap-on` parses flags, calls `lib/ui.sh scan --query "Sign In"`.
3. `scan` calls `ui_get_source_xml` → `python/wda_request.py` → curl-equivalent HTTP GET on WDA `/session/<sid>/source`.
4. `python/parse_source.py` parses the XML, applies the region + query filter, emits the candidate elements as JSON.
5. `tap-on` picks the best match, computes its center, calls `lib/action.sh tap`.
6. `tap` does its own UI roundtrip (`actions` endpoint) via `wda_request.py`.
7. On stale session (404 + "Session does not exist"), `wda_request.py` deletes the cached `wda-session-<udid>.id`, creates a fresh session, and retries once.
8. If `--auto-popup` was set, `popup.sh dismiss` runs after a 0.8s delay, snapshots, matches against `data/popup_rules.json`, and either taps the chosen button or returns `found:false`.

## Extending

- **Add a new verb**: add a new function in the appropriate `lib/*.sh`, then add a case in `bin/ios-harness`.
- **Add a popup rule**: append to `data/popup_rules.json` — `signals` are case-insensitive regex against any visible label/name/value, `buttons` are exact (case-insensitive) labels grouped by `allow`/`deny`/`default`.
- **Add a new device size**: append to `data/coordinates.json`. The skill always prefers WDA's reported window size; this file is only a documentation reference.
- **Override paths**: set `IOS_HARNESS_HOME`, `IOS_HARNESS_WDA_PORT`, `IOS_HARNESS_WDA_REPO`, `IOS_HARNESS_WDA_REF` env vars before invoking.

