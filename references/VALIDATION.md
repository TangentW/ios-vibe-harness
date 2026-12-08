# Validation and measurements — 2026-12-09

Baseline: `dc974e9`. Host: Apple Silicon macOS, Xcode 27.2 (27B52). WDA: pinned `v16.15.3`. Simulator: iPhone 17 Pro, iOS 26.3.1. Physical device: iPhone 17 Pro, iOS 27.0.1.

## Automated regressions

`python3 -m unittest discover -s tests -v`: 30 tests pass with both Python 3.14.6 and the Xcode-provided Python 3.9.6. Bash syntax checks and Python compilation also pass. Tests require permission to bind a local HTTP socket; image tests use macOS `sips`. Recording integration tests use FFmpeg/ffprobe (FFmpeg 9.1 on this host).

Coverage includes strict misses, duplicate-label ambiguity, exact/identifier matching, offscreen/disabled controls, one-snapshot batch queries, waiting before a tap, malformed snapshots, complete stability comparisons, bounded waits, lost action responses, read-only retries, stale sessions, clear-text endpoints, secret-free typing results, explicit device overrides, WDA reuse, popup scope/policy, device schema compatibility, ZIP integrity, crop geometry, unique image names, inline limits and corrupt-image failures.

## Simulator checks

A disposable UIKit fixture exercised actual scanning, identifiers, typing 99 characters then fully clearing the field, popup denial and empty-popup handling. Screenshots passed in portrait (1206×2622 pixels / 402×874 points) and landscape (2622×1206 / 874×402). An original-image crop preserved its offset and mapping without a new device capture. Chinese text and cropped/landscape previews were visually inspected.

Native video and a log follower were running when `session stop` executed. Both stopped before ZIP creation; ZIP integrity passed. AVFoundation loaded the recorded MP4 (6.59 seconds) and decoded a 1206×2622 frame.

## Physical device checks

Native screenshot and crash-report retrieval passed. WDA was built, signed and launched, then reused without replacing its session. The disposable UIKit fixture passed app activation, a three-query snapshot, identifier taps, 99-character input and complete clearing, popup denial, a strict miss with no unintended tap, stable waiting, native screenshot geometry and verified session archiving. The first-run wireless-data prompt was explicitly declined because this fixture is offline. A warm physical `setup` took 1.306 seconds; native screenshot plus preview/metadata took 0.683 seconds in the final run. Temporary test apps were removed and both WDA processes stopped successfully after validation.

CoreDevice screen recording remains unavailable on this device (`com.apple.coredevice.feature.screenrecording`, error 1001). The physical recorder now uses WDA MJPEG + FFmpeg instead; see the recording validation below. Optional physical console logging still requires `idevicesyslog`.

Environment issues encountered during validation: insufficient disk space, an Xcode account visible in the UI but unavailable to command-line provisioning, and an untrusted developer certificate. The user supplied disk space, sign-in and device trust. The temporary fixture needed Scene lifecycle support on iOS 27; its crash report identified that failure. Existing customized WDA sources were preserved.

## Timing

Five samples per case; values below are medians. Each comparison used the same screen/HTTP fixture, a warm WDA session and an isolated harness home. The optimized three-check case uses repeated `--query`; the optimized wait/tap/wait case uses `tap-on --wait` followed by `wait-for`.

| Scenario | Before, running Simulator | After | Reduction |
| --- | ---: | ---: | ---: |
| Single targeted scan | 0.3140 s | 0.2674 s | 14.8% |
| Check three labels | 0.8371 s | 0.2867 s | 65.8% |
| Wait → tap → verify | 1.8308 s | 1.1432 s | 37.6% |

A separate local HTTP fixture isolates CLI overhead from XCTest/device latency:

| Scenario | Before | After | HTTP requests |
| --- | ---: | ---: | ---: |
| Single targeted scan | 0.2193 s | 0.1315 s | 2 → 1 |
| Check three labels | 0.6456 s | 0.1299 s | 6 → 1 |
| Wait → tap → verify | 0.9759 s | 0.2766 s | 8 → 3 |

Reproduce the local comparison with `python3 tests/benchmark.py --before /absolute/path/to/baseline-checkout`. Results depend on host load and UI complexity; these are measured cases, not a guarantee for every app or an entire AI task.

## Text and image size

Text tokens at `9e081a7` (before the recording documentation addition), measured with `js-tiktoken@1.0.21`, `o200k_base` (measurement-only dependency, not part of the harness):

| Input | Before | After | Reduction |
| --- | ---: | ---: | ---: |
| Main SKILL.md | 7,241 tokens | 2,480 tokens | 65.8% |
| 30 Chinese controls, compact scan | 1,205 tokens | 799 tokens | 33.7% |
| Missing query on that fixture | 1,243 tokens | 48 tokens | 96.1% |

The Chinese fixture has 30 enabled visible buttons labelled `测试按钮0` through `测试按钮29`. The miss query is `没有这个按钮`. Detailed references are loaded on demand and are not included in the entry-document token count.

A 1206×2622 screenshot becomes a 588×1280 preview: 76.2% fewer pixels while retaining the original. One physical native preview measured 47,368 bytes. Actual vision-token use depends on model/image processing; no billing reduction is claimed from pixel counts. Paths avoid embedding base64 text in normal responses.

## Physical recording validation

The WDA MJPEG backend was verified on the connected iPhone above, using an offline disposable UIKit fixture. Explicit start/stop recorded 9.5 seconds (95 frames, 338,014 bytes); a second recording was stopped automatically by `session stop` (2.2 seconds, 22 frames, 41,487 bytes). Both are silent H.264 MP4s, 588×1280 at 10 fps. FFmpeg decoded every frame without errors; an extracted frame was visually checked for legible English/Chinese text. Both MP4s and their completed metadata sidecars were in the ZIP; archived video bytes matched the originals exactly.

While recording, identifier taps, input, clearing, popup denial and result verification passed. A fresh-install wireless-data prompt initially interrupted the fixture test; it was explicitly denied and the complete flow rerun successfully. Custom MJPEG port 9101 worked on the real device. `end` finalized an active recording before stopping WDA, after which session archiving still passed. Simulator recording and automatic archiving were also rechecked with the unchanged simctl backend.

Six new regression tests cover real FFmpeg encoding/finalization against a local MJPEG stream (including orientation changes and proxy bypass), automatic ZIP capture, unavailable MJPEG, unavailable WDA, stream disconnects, and missing FFmpeg. Failed captures block successful archiving even after explicit stop has removed runtime state, or when startup produced only failure metadata. Code review checked signal forwarding, first-frame readiness, completion checks, proxy handling, target/port propagation, JSON errors and simulator compatibility.

A final isolated timing comparison ran after all build/regression jobs finished: recording off/on/on/off repeated twice, three samples per block (12 per condition), the same fixture and warm WDA. Times include the CLI round trip.

| Operation | Recording off, median | Recording on, median |
| --- | ---: | ---: |
| Targeted scan | 0.2789 s | 0.2526 s |
| Tap with wait → verify result | 1.2828 s | 1.2221 s |

Across four recordings, start readiness took a median 0.9615 s and explicit stop/finalization 0.2399 s. No UI latency increase was observed in this fixture; the slightly lower medians with recording are not evidence of a general speedup. These results do not characterize animation-heavy apps or sustained device power/thermal cost. Recording output stays on disk; the CLI returns paths rather than frame/base64 payloads.
