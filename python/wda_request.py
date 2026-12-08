#!/usr/bin/env python3
"""Small, standard-library WebDriverAgent client shared by CLI commands."""
from __future__ import annotations

import argparse
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.request


class WDAError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.payload = {"ok": False, "error_code": code, "message": message}


def read_session_id(path):
    if not path:
        return None
    try:
        with open(path) as stream:
            return stream.read().strip() or None
    except FileNotFoundError:
        return None


def write_session_id(path, sid):
    if not path:
        return
    if sid is None:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
        return
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w") as stream:
        stream.write(sid)
    os.replace(tmp, path)


def _do(base_url, method, path, body, timeout):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        base_url.rstrip("/") + path, data=data, method=method,
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=timeout) as response:
            return response.status, response.read().decode("utf-8")
    except urllib.error.HTTPError as error:
        with error:
            return error.code, error.read().decode("utf-8", errors="replace")
    except (OSError, urllib.error.URLError, http.client.HTTPException) as error:
        return -1, str(error)


def create_session(base_url, timeout):
    status, text = _do(base_url, "POST", "/session", {
        "capabilities": {"alwaysMatch": {}, "firstMatch": [{}]}
    }, timeout)
    if not 200 <= status < 300:
        raise WDAError("wda_session_create_failed", f"HTTP {status}: {text[:300]}")
    try:
        data = json.loads(text)
        value = data.get("value")
        sid = data.get("sessionId") or (value.get("sessionId") if isinstance(value, dict) else None)
    except (ValueError, AttributeError):
        sid = None
    if not sid:
        raise WDAError("wda_session_create_failed", "WDA returned no session ID")
    return sid


def request(base_url, method, path, body=None, session_file=None,
            ensure_session=False, timeout=30, retry=2):
    """Bound the whole request, including session creation and safe retries."""
    deadline = time.monotonic() + timeout

    def remaining():
        seconds = deadline - time.monotonic()
        if seconds <= 0:
            raise WDAError("wda_timeout", f"Timed out requesting {path}")
        return seconds

    sid = read_session_id(session_file)
    if ensure_session and not sid:
        sid = create_session(base_url, remaining())
        write_session_id(session_file, sid)
    recovered = False
    attempts = 0
    while True:
        status, text = _do(base_url, method, path.replace("{session}", sid or ""), body, remaining())
        if 200 <= status < 300:
            try:
                result = json.loads(text)
            except ValueError:
                raise WDAError("wda_response_invalid", "WDA returned invalid JSON")
            if isinstance(result, dict):
                return result
            raise WDAError("wda_response_invalid", "WDA returned a non-object response")
        if status == 404 and ("invalid session id" in text or "Session does not exist" in text) and not recovered:
            write_session_id(session_file, None)
            sid = create_session(base_url, remaining())
            write_session_id(session_file, sid)
            recovered = True
            continue
        if method not in ("GET", "HEAD") and (status == -1 or status >= 500):
            raise WDAError("action_result_unknown", f"Response unavailable for {method} {path}. Observe the device before retrying. {text[:200]}")
        attempts += 1
        if (status == -1 or status >= 500) and attempts < max(1, retry):
            time.sleep(min(0.2 * attempts, remaining()))
            continue
        code = "wda_unreachable" if status == -1 else "wda_http_error"
        raise WDAError(code, f"HTTP {status}: {text[:300]}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("base_url")
    ap.add_argument("method")
    ap.add_argument("path")
    ap.add_argument("--body-json")
    ap.add_argument("--session-file")
    ap.add_argument("--ensure-session", action="store_true")
    ap.add_argument("--retry", type=int, default=2)
    ap.add_argument("--timeout", type=float, default=30)
    args = ap.parse_args()
    try:
        body = json.loads(args.body_json) if args.body_json else None
        result = request(args.base_url, args.method, args.path, body,
                         args.session_file, args.ensure_session, args.timeout, args.retry)
        print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
        return 0
    except WDAError as error:
        print(json.dumps(error.payload, ensure_ascii=False))
        return 1
    except (ValueError, OSError) as error:
        print(json.dumps({"ok": False, "error_code": "wda_client_error", "message": str(error)}))
        return 1


if __name__ == "__main__":
    sys.exit(main())
