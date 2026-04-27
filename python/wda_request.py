#!/usr/bin/env python3
"""Tiny HTTP client for the WebDriverAgent JSON-WDA protocol.

Stdlib only. Used by lib/*.sh modules — invoked as:

    python3 python/wda_request.py <base_url> <method> <path> [--body-json '<json>']
                                  [--session-file <path>]
                                  [--ensure-session]
                                  [--retry N]
                                  [--timeout SEC]

Behavior:
  - When --session-file is given, the tool reads/writes the WDA session id there.
  - When --ensure-session is set, will create a session if the file is empty/stale.
  - On a 404 with "invalid session id" or "Session does not exist", the session
    file is wiped and the request is retried once with a freshly-created session.
  - Output: prints the response JSON (or {"value": <text>} for non-JSON 2xx).
  - Non-2xx -> exit 1, prints structured error JSON.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request


def read_session_id(path: str | None) -> str | None:
    if not path:
        return None
    try:
        with open(path) as f:
            sid = f.read().strip()
            return sid or None
    except FileNotFoundError:
        return None


def write_session_id(path: str | None, sid: str | None) -> None:
    if not path:
        return
    if sid is None:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
        return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(sid)
    os.replace(tmp, path)


def _do(
    base_url: str,
    method: str,
    path: str,
    body: dict | None,
    timeout: float,
) -> tuple[int, str]:
    url = base_url.rstrip("/") + path
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(
        url=url,
        data=data,
        method=method,
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", errors="replace") if e.fp else ""
    except urllib.error.URLError as e:
        return -1, json.dumps({"error": "connection_failed", "reason": str(e.reason)})
    except (TimeoutError, ConnectionError) as e:
        return -1, json.dumps({"error": "connection_failed", "reason": str(e)})


def create_session(base_url: str, timeout: float) -> str:
    status, text = _do(
        base_url,
        "POST",
        "/session",
        {"capabilities": {"alwaysMatch": {}, "firstMatch": [{}]}},
        timeout,
    )
    if status < 200 or status >= 300:
        raise RuntimeError(f"createSession failed: HTTP {status} body={text[:300]}")
    parsed = json.loads(text)
    sid = (
        parsed.get("sessionId")
        or parsed.get("value", {}).get("sessionId")
        if isinstance(parsed.get("value"), dict)
        else None
    )
    if not sid:
        raise RuntimeError(f"createSession missing sessionId: {text[:300]}")
    return sid


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("base_url")
    ap.add_argument("method")
    ap.add_argument("path")
    ap.add_argument("--body-json", default=None)
    ap.add_argument("--session-file", default=None)
    ap.add_argument("--ensure-session", action="store_true")
    ap.add_argument("--retry", type=int, default=2)
    ap.add_argument("--timeout", type=float, default=30.0)
    args = ap.parse_args()

    body = json.loads(args.body_json) if args.body_json else None

    sid = read_session_id(args.session_file)
    if args.ensure_session and not sid:
        try:
            sid = create_session(args.base_url, args.timeout)
            write_session_id(args.session_file, sid)
        except Exception as e:
            print(json.dumps({"ok": False, "error_code": "wda_session_create_failed", "message": str(e)}))
            return 1

    path = args.path.replace("{session}", sid or "")

    last_err: dict = {}
    for attempt in range(max(1, args.retry)):
        status, text = _do(args.base_url, args.method, path, body, args.timeout)
        if status == -1:
            # Connection-level error: maybe transient (build/restart). Backoff a bit.
            last_err = {"error_code": "wda_unreachable", "message": text}
            time.sleep(0.5 * (attempt + 1))
            continue
        if 200 <= status < 300:
            try:
                print(text)
            except BrokenPipeError:
                pass
            return 0
        # WDA stale-session recovery.
        if status == 404 and ("invalid session id" in text or "Session does not exist" in text):
            if args.session_file:
                write_session_id(args.session_file, None)
            try:
                sid = create_session(args.base_url, args.timeout)
                write_session_id(args.session_file, sid)
            except Exception as e:
                print(json.dumps({"ok": False, "error_code": "wda_session_create_failed", "message": str(e)}))
                return 1
            path = args.path.replace("{session}", sid or "")
            last_err = {"error_code": "wda_session_stale", "message": text}
            continue
        last_err = {"error_code": "wda_http_error", "message": f"HTTP {status}: {text[:300]}"}
        # 5xx: retry; 4xx (other): bail.
        if status >= 500:
            time.sleep(0.4 * (attempt + 1))
            continue
        break

    print(json.dumps({"ok": False, **last_err}))
    return 1


if __name__ == "__main__":
    sys.exit(main())
