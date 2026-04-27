#!/usr/bin/env bash
# Subcommands: session start, session stop, session info
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

cmd_start() {
    [[ $# -ge 1 ]] || hh_die "usage" "Missing session name" "Usage: session start <name> [--description \"...\"]"
    local name="$1"; shift
    local desc=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --description) desc="$2"; shift 2 ;;
            --description=*) desc="${1#--description=}"; shift ;;
            *) shift ;;
        esac
    done
    local existing
    existing=$(hh_state_get "current_session_path")
    if [[ -n "$existing" ]] && [[ -d "$existing" ]]; then
        hh_warn "An open session already exists at $existing — closing it first."
        cmd_stop >/dev/null 2>&1 || true
    fi

    local ts; ts=$(date +"%Y%m%d-%H%M%S")
    local safe; safe=$(echo "$name" | tr -c 'a-zA-Z0-9._-' '-' | sed 's/-\+/-/g')
    local dir="$HARNESS_SESSIONS_DIR/${ts}-${safe}"
    mkdir -p "$dir"
    : > "$dir/transcript.jsonl"

    hh_python -c '
import json, os, sys, time
meta={
    "name": sys.argv[1],
    "description": sys.argv[2] or None,
    "created_at": time.time(),
    "udid": sys.argv[3] or None,
    "kind": sys.argv[4] or None,
    "host": os.uname().nodename,
}
print(json.dumps(meta, indent=2))
' "$name" "$desc" "$(hh_state_get current_udid)" "$(hh_state_get current_kind)" > "$dir/meta.json"

    hh_state_set "current_session_path" "$dir"

    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"session_start","path":sys.argv[1],"name":sys.argv[2]},indent=2))
' "$dir" "$name"
}

cmd_stop() {
    local sp; sp=$(hh_state_get "current_session_path")
    [[ -n "$sp" ]] || hh_die "no_session" "No active session." "Run 'session start <name>' first."
    [[ -d "$sp" ]] || hh_die "no_session" "Session folder gone: $sp" ""

    # Append a closing entry.
    hh_python - "$sp/transcript.jsonl" <<'PY'
import json, sys, time
path = sys.argv[1]
with open(path, "a") as f:
    f.write(json.dumps({"ts": time.time(), "kind": "session.stop"}) + "\n")
PY

    # Try to make a zip of the entire folder for easy sharing.
    local zipf="${sp}.zip"
    rm -f "$zipf"
    if command -v zip >/dev/null 2>&1; then
        (cd "$(dirname "$sp")" && zip -qr "$(basename "$zipf")" "$(basename "$sp")") || true
    fi

    hh_state_unset "current_session_path"

    # Compute summary of artifact counts.
    hh_python - "$sp" "$zipf" <<'PY'
import json, os, sys
folder, zipf = sys.argv[1], sys.argv[2]
counts = {"png": 0, "mp4": 0, "log": 0, "json": 0, "ips": 0, "crash": 0, "other": 0}
for root, dirs, files in os.walk(folder):
    for f in files:
        ext = f.split(".")[-1].lower()
        counts[ext if ext in counts else "other"] += 1
print(json.dumps({"ok": True, "action": "session_stop", "path": folder, "zip": zipf if os.path.exists(zipf) else None, "artifacts": counts}, indent=2))
PY
}

cmd_info() {
    local field=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --field) field="$2"; shift 2 ;;
            --field=*) field="${1#--field=}"; shift ;;
            *) shift ;;
        esac
    done
    local sp; sp=$(hh_state_get "current_session_path")
    if [[ -z "$sp" ]]; then
        if [[ "$field" == "path" ]]; then echo ""; return 0; fi
        hh_python -c 'print("{\"ok\":true,\"active\":false}")'
        return 0
    fi
    if [[ "$field" == "path" ]]; then
        echo "$sp"
        return 0
    fi
    hh_python - "$sp" <<'PY'
import json, os, sys
folder = sys.argv[1]
meta = {}
mp = os.path.join(folder, "meta.json")
if os.path.exists(mp):
    try:
        meta = json.load(open(mp))
    except Exception:
        meta = {}
transcript = []
tp = os.path.join(folder, "transcript.jsonl")
if os.path.exists(tp):
    for line in open(tp):
        try:
            transcript.append(json.loads(line))
        except Exception:
            pass
print(json.dumps({
    "ok": True, "active": True,
    "path": folder, "meta": meta,
    "transcript_count": len(transcript),
    "last_events": transcript[-10:],
}, indent=2))
PY
}

case "${1:-}" in
    start) shift; cmd_start "$@" ;;
    stop)  shift; cmd_stop "$@" ;;
    info)  shift; cmd_info "$@" ;;
    *)     hh_die "usage" "Unknown session subcommand: ${1:-}" "Use: session start <name> | session stop | session info" ;;
esac
