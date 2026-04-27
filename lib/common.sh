#!/usr/bin/env bash
# Shared helpers. Sourced by every command module.
# Conventions:
#   - Errors -> stderr + JSON on stdout + non-zero exit.
#   - Success -> JSON on stdout + zero exit.
#   - Logs (informational) -> stderr only.
#   - Never read stdin unless explicitly documented.

set -u
set -o pipefail

# Skill root (resolved once).
HARNESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HARNESS_BIN="$HARNESS_ROOT/bin"
HARNESS_LIB="$HARNESS_ROOT/lib"
HARNESS_PY="$HARNESS_ROOT/python"
HARNESS_DATA="$HARNESS_ROOT/data"

# State / artifact directories live under $HOME so multiple projects share one.
HARNESS_HOME="${IOS_HARNESS_HOME:-$HOME/.ios-vibe-harness}"
HARNESS_STATE_DIR="$HARNESS_HOME"
HARNESS_STATE_FILE="$HARNESS_STATE_DIR/state.json"
HARNESS_SESSIONS_DIR="$HARNESS_STATE_DIR/sessions"
HARNESS_WDA_BUILD_DIR="$HARNESS_STATE_DIR/wda-build"
HARNESS_LOG_DIR="$HARNESS_STATE_DIR/logs"
HARNESS_RUNTIME_DIR="$HARNESS_STATE_DIR/run"

mkdir -p "$HARNESS_STATE_DIR" "$HARNESS_SESSIONS_DIR" "$HARNESS_WDA_BUILD_DIR" \
         "$HARNESS_LOG_DIR" "$HARNESS_RUNTIME_DIR" 2>/dev/null || true

# Default WDA HTTP port. Real device requires the per-device tunnel IP plus this port.
HARNESS_WDA_PORT="${IOS_HARNESS_WDA_PORT:-8100}"

# ---------- logging ----------
hh_log() {
    # hh_log LEVEL "message"
    local level="$1"; shift
    local ts
    ts=$(date '+%H:%M:%S')
    printf '[%s] %-4s %s\n' "$ts" "$level" "$*" >&2
}
hh_info()  { hh_log "INFO" "$*"; }
hh_warn()  { hh_log "WARN" "$*"; }
hh_error() { hh_log "ERR " "$*"; }

# ---------- json output ----------
hh_emit_ok() {
    # hh_emit_ok '<json fragment>'  (must be a valid JSON object body)
    printf '%s\n' "$1"
}

hh_emit_err() {
    # hh_emit_err <error_code> "<message>" ["<fix hint>"]
    local code="$1" msg="$2" fix="${3:-}"
    python3 - "$code" "$msg" "$fix" <<'PY'
import json, sys
code, msg, fix = sys.argv[1], sys.argv[2], sys.argv[3]
out = {"ok": False, "error_code": code, "message": msg}
if fix:
    out["fix"] = fix
print(json.dumps(out))
PY
}

hh_die() {
    # hh_die <error_code> "<message>" ["<fix>"]
    hh_emit_err "$@" >&1
    hh_error "$2"
    exit 1
}

# ---------- requirements ----------
hh_require_macos() {
    if [[ "$(uname -s)" != "Darwin" ]]; then
        hh_die "host_unsupported" "ios-vibe-harness only runs on macOS." "Use a Mac with Xcode installed."
    fi
}

hh_require_cmd() {
    # hh_require_cmd <bin> <error_code> <fix>
    command -v "$1" >/dev/null 2>&1 || hh_die "$2" "Command not found: $1" "$3"
}

# Run a command with a deadline (seconds). Falls back to plain run if neither
# `timeout` nor `gtimeout` exists. Echoes whatever the command echoed; returns
# the command's exit code or 124 on timeout (matching GNU timeout).
hh_with_timeout() {
    local secs="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        timeout "$secs" "$@"
        return $?
    fi
    if command -v gtimeout >/dev/null 2>&1; then
        gtimeout "$secs" "$@"
        return $?
    fi
    # Pure-bash fallback: spawn the command, kill it after $secs.
    "$@" &
    local pid=$!
    local elapsed=0
    while kill -0 "$pid" 2>/dev/null; do
        if [[ $elapsed -ge $secs ]]; then
            kill -TERM "$pid" 2>/dev/null
            sleep 0.5
            kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 0.5
        elapsed=$((elapsed + 1))
    done
    wait "$pid"
}

# Tries to find a usable python3 once, caches the path in HARNESS_PYTHON.
hh_python() {
    if [[ -z "${HARNESS_PYTHON:-}" ]]; then
        if command -v python3 >/dev/null 2>&1; then
            HARNESS_PYTHON="$(command -v python3)"
        elif command -v /usr/bin/python3 >/dev/null 2>&1; then
            HARNESS_PYTHON=/usr/bin/python3
        else
            hh_die "python_missing" "python3 not found on PATH." "Install Xcode CLI tools: xcode-select --install"
        fi
    fi
    "$HARNESS_PYTHON" "$@"
}

# ---------- state file (selected device, etc.) ----------
hh_state_get() {
    # hh_state_get <key>
    [[ -f "$HARNESS_STATE_FILE" ]] || { echo ""; return; }
    hh_python -c '
import json,sys
try:
    d=json.load(open(sys.argv[1]))
except Exception:
    d={}
v=d.get(sys.argv[2],"")
if isinstance(v,(dict,list)):
    print(json.dumps(v))
else:
    print(v if v is not None else "")
' "$HARNESS_STATE_FILE" "$1"
}

hh_state_set() {
    # hh_state_set <key> <value>
    hh_python - "$HARNESS_STATE_FILE" "$1" "$2" <<'PY'
import json, os, sys
path, key, value = sys.argv[1], sys.argv[2], sys.argv[3]
d = {}
if os.path.exists(path):
    try:
        d = json.load(open(path))
    except Exception:
        d = {}
d[key] = value
os.makedirs(os.path.dirname(path), exist_ok=True)
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(d, f, indent=2)
os.replace(tmp, path)
PY
}

hh_state_unset() {
    hh_python - "$HARNESS_STATE_FILE" "$1" <<'PY'
import json, os, sys
path, key = sys.argv[1], sys.argv[2]
if not os.path.exists(path): sys.exit(0)
try:
    d = json.load(open(path))
except Exception:
    sys.exit(0)
d.pop(key, None)
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(d, f, indent=2)
os.replace(tmp, path)
PY
}

# ---------- target resolution ----------
hh_resolve_udid() {
    # If --udid <id> in args, callers should pre-extract; this just returns the saved one.
    # Echoes the udid (may be empty) and target_kind (simulator|physical|"") on two lines.
    local saved_udid saved_kind
    saved_udid=$(hh_state_get "current_udid")
    saved_kind=$(hh_state_get "current_kind")
    printf '%s\n%s\n' "$saved_udid" "$saved_kind"
}

# Tests whether a UDID looks like a simulator (UUID format) vs a physical device.
hh_is_physical_udid() {
    # hh_is_physical_udid <udid>  -> exits 0 if physical, 1 if simulator
    local udid="$1"
    if [[ "$udid" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
        return 1   # simulator
    fi
    return 0       # physical
}

# Pulls --udid <X> from a positional arg list, leaves the rest in REPLY_ARGS.
# Usage:
#   declare -a REPLY_ARGS
#   hh_pop_udid "$@"
#   set -- ${REPLY_ARGS[@]+"${REPLY_ARGS[@]}"}
hh_pop_udid() {
    REPLY_ARGS=()
    REPLY_UDID=""
    REPLY_TEXT=0
    REPLY_NO_POPUP=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --udid)         REPLY_UDID="$2"; shift 2 ;;
            --udid=*)       REPLY_UDID="${1#--udid=}"; shift ;;
            --text)         REPLY_TEXT=1; shift ;;
            --no-popup-check) REPLY_NO_POPUP=1; shift ;;
            *)              REPLY_ARGS+=("$1"); shift ;;
        esac
    done
}

# After hh_pop_udid: ensures we have a usable UDID + kind. Sets HARNESS_UDID and HARNESS_KIND.
hh_ensure_target() {
    HARNESS_UDID="${REPLY_UDID:-}"
    if [[ -z "$HARNESS_UDID" ]]; then
        HARNESS_UDID=$(hh_state_get "current_udid")
    fi
    if [[ -z "$HARNESS_UDID" ]]; then
        hh_die "no_target" "No device selected. Run: ios-harness devices, then: ios-harness use <udid>." \
               "Run 'ios-harness devices' to discover, then 'ios-harness use <udid|auto>'."
    fi
    if hh_is_physical_udid "$HARNESS_UDID"; then
        HARNESS_KIND="physical"
    else
        HARNESS_KIND="simulator"
    fi
}

# ---------- session ----------
hh_session_path() {
    hh_state_get "current_session_path"
}

hh_session_record() {
    # hh_session_record <event_kind> <json_fragment>
    local sp
    sp=$(hh_session_path)
    [[ -n "$sp" ]] || return 0
    [[ -d "$sp" ]] || return 0
    local kind="$1" payload="$2"
    hh_python - "$sp/transcript.jsonl" "$kind" "$payload" <<'PY'
import json, sys, time
path, kind, payload = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    body = json.loads(payload) if payload else {}
except Exception:
    body = {"raw": payload}
entry = {"ts": time.time(), "kind": kind, **body}
with open(path, "a") as f:
    f.write(json.dumps(entry) + "\n")
PY
}

# ---------- wda http helpers ----------
hh_wda_base_url() {
    # Echoes the base URL for the current target.
    # For simulator: localhost:<port>
    # For physical:  http://<tunnel_ip>:<port>
    # Returns non-zero (and writes nothing to stdout) when the tunnel is
    # unresolvable. Callers must check the return value — calling hh_die from
    # inside a $() command-substitution only kills the subshell, not the parent.
    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        echo "http://127.0.0.1:$HARNESS_WDA_PORT"
        return 0
    fi
    local tunnel
    tunnel=$(hh_state_get "tunnel_${HARNESS_UDID}")
    if [[ -z "$tunnel" ]]; then
        tunnel=$("$HARNESS_LIB/wda.sh" _tunnel_ip "$HARNESS_UDID" 2>/dev/null) || true
        [[ -n "$tunnel" ]] && hh_state_set "tunnel_${HARNESS_UDID}" "$tunnel"
    fi
    if [[ -z "$tunnel" ]]; then
        return 1
    fi
    if [[ "$tunnel" == *:* ]]; then
        echo "http://[$tunnel]:$HARNESS_WDA_PORT"
    else
        echo "http://$tunnel:$HARNESS_WDA_PORT"
    fi
}

# Helper: get the WDA base url or die in the caller's shell.
# Also performs a fast (~50 ms) liveness probe — if WDA isn't actually
# responding, we wipe stale state and surface a clean wda_unreachable error
# instead of letting downstream HTTP calls produce misleading codes like
# screenshot_failed or app_not_installed.
hh_require_wda_base() {
    local base
    if ! base=$(hh_wda_base_url); then
        if [[ "$HARNESS_KIND" == "physical" ]]; then
            hh_die "wda_unreachable" "Could not resolve CoreDevice tunnel IP for $HARNESS_UDID." \
                   "Re-plug the iPhone via USB, unlock it, tap Trust on this Mac if prompted, then run 'ios-harness setup' again."
        else
            hh_die "wda_unreachable" "Cannot determine WDA base URL." "Run 'ios-harness setup'."
        fi
    fi
    # Skip probe in setup itself (it is the thing that brings WDA up).
    if [[ "${HH_SKIP_WDA_PROBE:-0}" != "1" ]]; then
        if ! curl -sS --max-time 2 "${base}/status" 2>/dev/null \
                | hh_python -c 'import json,sys
try:
    d=json.load(sys.stdin)
    sys.exit(0 if d.get("value",{}).get("ready") else 1)
except Exception:
    sys.exit(1)' 2>/dev/null; then
            hh_state_unset "wda_ready_${HARNESS_UDID}"
            rm -f "$(hh_session_id_file)" 2>/dev/null || true
            hh_die "wda_unreachable" \
                   "WDA is not responding on ${base}. The runner may have been killed by an agent sandbox cleaning up background processes between tool calls." \
                   "Run 'ios-harness setup' to relaunch WDA (typically <10 s once the build is cached)."
        fi
    fi
    echo "$base"
}

hh_session_id_file() {
    # Per-target WDA session id cache (stale auto-recovered). Optional UDID
    # arg lets callers (like cmd_end) reference a specific target without
    # having gone through hh_ensure_target.
    local udid="${1:-${HARNESS_UDID:-}}"
    [[ -n "$udid" ]] || udid=$(hh_state_get current_udid)
    [[ -n "$udid" ]] || udid="unknown"
    echo "$HARNESS_RUNTIME_DIR/wda-session-${udid}.id"
}

# Cached screen size. Echoes "<w> <h>"; falls back to 393x852 on total failure.
# Used by action validators and parser callers; see ui.sh cmd_screen_size for
# the user-facing verb. Caches via state.json so taps in a long test session
# don't pay /window/size repeatedly.
hh_get_screen_size() {
    local cached
    cached=$(hh_state_get "screen_${HARNESS_UDID}")
    if [[ -n "$cached" ]] && [[ "$cached" =~ ^[0-9]+\ [0-9]+$ ]]; then
        echo "$cached"
        return 0
    fi
    local base
    if ! base=$(hh_wda_base_url); then echo "393 852"; return 0; fi
    local sid_file; sid_file=$(hh_session_id_file)
    local out
    out=$(hh_python "$HARNESS_PY/wda_request.py" "$base" GET "/session/{session}/window/size" \
        --session-file "$sid_file" --ensure-session --timeout 10 2>/dev/null || echo '')
    local sz=""
    if [[ -n "$out" ]]; then
        sz=$(echo "$out" | hh_python -c '
import json,sys
try:
    d=json.load(sys.stdin)
    v=d.get("value",{})
    print(int(v["width"]), int(v["height"]))
except Exception:
    sys.exit(1)
' 2>/dev/null || true)
    fi
    if [[ -z "$sz" ]] || [[ ! "$sz" =~ ^[0-9]+\ [0-9]+$ ]]; then
        echo "393 852"
        return 0
    fi
    hh_state_set "screen_${HARNESS_UDID}" "$sz"
    echo "$sz"
}

