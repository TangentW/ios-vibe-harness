> English · [简体中文](./README.zh-CN.md)

# ios-vibe-harness

A Cursor / Codex / Claude Code skill for AI-driven iOS UI testing on **real iPhones** and the **iOS Simulator**.

- No npm package, MCP server or Python pip dependencies; FFmpeg is required only for physical recording.
- Works in any agent that can run shell commands.
- Drives both real devices and simulators through WebDriverAgent (HTTP).
- Built-in popup auto-dismisser, session artifact archive, device log capture, crash log pull, video recording, status-bar override.

## What you need

- macOS (Apple Silicon or Intel).
- Xcode (full app from the App Store, not just CLI tools) — for building WebDriverAgent.
- A free or paid Apple Developer account if you're targeting a physical iPhone.
- For physical screen recording: FFmpeg (`brew install ffmpeg`) and a running WDA (`bin/ios-harness setup`).
- An iPhone with **Developer Mode** enabled (Settings → Privacy & Security → Developer Mode), or a booted iOS Simulator. Both work.

## Installing the skill

The skill is a single folder. Drop it (or symlink it) into your agent's skills directory:


| Agent                            | Where                                                              |
| -------------------------------- | ------------------------------------------------------------------ |
| Claude Code                      | `~/.claude/skills/ios-vibe-harness/`                               |
| Cursor                           | `~/.cursor/skills/ios-vibe-harness/`                               |
| Codex CLI                        | `~/.codex/skills/ios-vibe-harness/` (and add to your codex config) |
| Project-local (any of the above) | `<project>/.claude/skills/ios-vibe-harness/`, etc.                 |


Example: link this folder into all three.

```bash
ln -s "$(pwd)" ~/.claude/skills/ios-vibe-harness
ln -s "$(pwd)" ~/.cursor/skills/ios-vibe-harness
ln -s "$(pwd)" ~/.codex/skills/ios-vibe-harness
```

After linking, restart your agent so it discovers the skill. The agent will load `SKILL.md` automatically when its description matches the user's request.

## Verify it's working

In any of the supported agents, ask:

> "List the iPhones and simulators you can see, and tell me what's connected."

The agent should run `bin/ios-harness doctor` and `bin/ios-harness devices`, then summarize.

You can also dry-run the CLI directly:

```bash
bin/ios-harness doctor
bin/ios-harness devices
```

## Layout

```
ios-vibe-harness/
├── SKILL.md                  # Main entry point read by AI agents
├── README.md                 # This file
├── bin/
│   └── ios-harness           # CLI dispatcher
├── lib/                      # Per-verb bash modules
├── python/                   # WDA HTTP client + parsers (stdlib only)
├── data/
│   ├── popup_rules.json      # Catalog of dismissable iOS popups
│   └── coordinates.json      # Reference iPhone screen sizes
├── references/               # Long-form docs read on demand
└── examples/                 # Worked walkthroughs
```

## How it relates to other tools

- `ios-vibe-harness` (this) — a self-contained skill folder; the AI runs `bin/ios-harness <verb>` directly. Best fit when you want native iOS testing inside any agent without a daemon or per-agent config.
- `appium` + `appium-xcuitest-driver` — heavyweight, multi-language, server-based. Best fit when you already have a Java/JS/Python test suite that targets the WebDriver protocol.
- `xcrun simctl` / `xcrun devicectl` — built-in Xcode tools, fine for manual operations but no UI scanning, no popup handling, no session/artifact archive.

This skill uses WebDriverAgent (the core of `appium-xcuitest-driver`) under the hood, but does not require Appium itself.

## Reading order for AI agents

1. `SKILL.md` (loaded automatically).
2. On first physical-device run, `references/TROUBLESHOOTING.md` (lazy).
3. Before unfamiliar popups, `references/POPUP_CATALOG.md`.
4. For complex test design, `references/EXAMPLES.md` and `examples/login-flow.md`.

## License

MIT — same as the WebDriverAgent dependency. WebDriverAgent itself is © Facebook / Apple Inc. / the Appium project; we don't bundle it, we clone it on first use.
## Reliable observations and smaller outputs

WDA is pinned to `v16.15.3`; source/configuration changes invalidate the relevant build cache. `scan --query Email --query Password` checks both labels in one snapshot. `tap-on --identifier login --wait 5s` combines waiting and tapping; missing or ambiguous matches fail without tapping another control.

Screenshots include a full PNG, a 1280 px JPEG preview and coordinate metadata, with `--from ... --crop ...` support. Open `preview_path` first. Session stop finishes recordings/log followers before verifying the archive. Physical recording uses WDA MJPEG + FFmpeg, producing a silent H.264 MP4 at 10 fps with a 1280 px long edge. Start confirms encoded frames, and failed/interrupted captures cannot be archived as successful recordings.

Regressions: `python3 -m unittest discover -s tests -v` (local HTTP socket access required; recording integration tests require FFmpeg/ffprobe). See [validation notes](references/VALIDATION.md) for measured results and coverage.
