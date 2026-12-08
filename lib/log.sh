#!/usr/bin/env bash
# Subcommands: logs (stream/print) and crashlog (pull)
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

cmd_logs() {
    # Default cap is 100 lines (was 200). For long captures use --follow which
    # streams to a file in the session and only returns the path.
    local bundle="" since="30s" follow=0 max_lines=100 grep_pat=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --bundle) bundle="$2"; shift 2 ;;
            --bundle=*) bundle="${1#--bundle=}"; shift ;;
            --since) since="$2"; shift 2 ;;
            --since=*) since="${1#--since=}"; shift ;;
            --follow) follow=1; shift ;;
            --max) max_lines="$2"; shift 2 ;;
            --max=*) max_lines="${1#--max=}"; shift ;;
            --grep) grep_pat="$2"; shift 2 ;;
            --grep=*) grep_pat="${1#--grep=}"; shift ;;
            *) shift ;;
        esac
    done
    hh_pop_udid "$@"
    hh_ensure_target

    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        # `xcrun simctl spawn <udid> log show|stream` works.
        if [[ "$follow" -eq 1 ]]; then
            local out_dir
            out_dir=$(hh_session_path)
            [[ -n "$out_dir" ]] || out_dir="$HARNESS_LOG_DIR"
            mkdir -p "$out_dir"
            local logf="$out_dir/console-${HARNESS_UDID}.log"
            local pidf="$HARNESS_RUNTIME_DIR/log-stream-${HARNESS_UDID}.pid"
            if [[ -f "$pidf" ]] && kill -0 "$(cat "$pidf")" 2>/dev/null; then
                hh_die "log_already_running" "log streaming already active (pid $(cat "$pidf"))" \
                       "Run 'logs' without --follow first, or call 'end' to clean up."
            fi
            local pred=()
            [[ -n "$bundle" ]] && pred+=(--predicate "subsystem == '$bundle' OR processImagePath CONTAINS '$bundle'")
            hh_python "$HARNESS_PY/background.py" start "$pidf" "$logf" xcrun simctl spawn "$HARNESS_UDID" log stream --style compact ${pred[@]+"${pred[@]}"} || hh_die log_start_failed "Cannot start log stream"
            local pid; pid=$(cat "$pidf")
            printf '%s\n' "$logf" > "${pidf%.pid}.path"
            hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"log_follow","pid":int(sys.argv[1]),"path":sys.argv[2]}))
' "$pid" "$logf"
            return 0
        fi
        local pred=()
        [[ -n "$bundle" ]] && pred+=(--predicate "subsystem == '$bundle' OR processImagePath CONTAINS '$bundle'")
        local since_arg=()
        [[ -n "$since" ]] && since_arg+=(--last "$since")
        local out
        out=$(xcrun simctl spawn "$HARNESS_UDID" log show --style compact ${since_arg[@]+"${since_arg[@]}"} ${pred[@]+"${pred[@]}"} 2>/dev/null) || hh_die log_read_failed "Cannot read simulator logs"
        if [[ -n "$grep_pat" ]]; then
            out=$(printf '%s\n' "$out" | grep -E "$grep_pat" || true)
        fi
        out=$(printf '%s\n' "$out" | tail -n "$max_lines")
        # Compact JSON; line count returned so the AI can decide if it needs more.
        printf '%s\n' "$out" | hh_python -c '
import json,sys
text=sys.stdin.read()
lines=[line for line in text.splitlines() if line]
print(json.dumps({"ok":True,"count":len(lines),"lines":lines},separators=(",",":")))
'
        return 0
    fi

    # Physical device: best-effort using `idevicesyslog` if installed, otherwise
    # use Console.app instructions.
    if command -v idevicesyslog >/dev/null 2>&1; then
        if [[ "$follow" -eq 1 ]]; then
            local out_dir
            out_dir=$(hh_session_path)
            [[ -n "$out_dir" ]] || out_dir="$HARNESS_LOG_DIR"
            mkdir -p "$out_dir"
            local logf="$out_dir/console-${HARNESS_UDID}.log"
            local pidf="$HARNESS_RUNTIME_DIR/log-stream-${HARNESS_UDID}.pid"
            if [[ -f "$pidf" ]] && kill -0 "$(cat "$pidf")" 2>/dev/null; then
                hh_die "log_already_running" "log streaming already active." "Call 'end' to clean up."
            fi
            local args=(-u "$HARNESS_UDID")
            [[ -n "$bundle" ]] && args+=(-p "$bundle")
            hh_python "$HARNESS_PY/background.py" start "$pidf" "$logf" idevicesyslog "${args[@]}" || hh_die log_start_failed "Cannot start log stream"
            local pid; pid=$(cat "$pidf")
            printf '%s\n' "$logf" > "${pidf%.pid}.path"
            hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"log_follow","pid":int(sys.argv[1]),"path":sys.argv[2]}))
' "$pid" "$logf"
            return 0
        fi
        local args=(-u "$HARNESS_UDID")
        [[ -n "$bundle" ]] && args+=(-p "$bundle")
        local raw
        local code=0
        raw=$(hh_with_timeout 5 idevicesyslog "${args[@]}" 2>/dev/null) || code=$?
        [[ "$code" -eq 0 || "$code" -eq 124 ]] || hh_die log_read_failed "idevicesyslog exited with code $code"
        if [[ -n "$grep_pat" ]]; then
            raw=$(printf '%s\n' "$raw" | grep -E "$grep_pat" || true)
        fi
        printf '%s\n' "$raw" | tail -n "$max_lines" \
            | hh_python -c '
import json,sys
lines=[line for line in sys.stdin.read().splitlines() if line]
print(json.dumps({"ok":True,"source":"idevicesyslog","count":len(lines),"lines":lines},separators=(",",":")))
'
        return 0
    fi

    hh_python -c '
import json
print(json.dumps({
    "ok": False,
    "error_code": "device_log_unavailable",
    "message": "Streaming logs from a physical iPhone needs `idevicesyslog` or Console.app.",
    "fix": "Install via Homebrew: brew install --HEAD libimobiledevice. Or open Console.app on this Mac, pick the iPhone in the sidebar.",
}, indent=2))
'
    exit 1
}

cmd_crashlog() {
    local mode="latest" bundle=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --latest) mode="latest"; shift ;;
            --all) mode="all"; shift ;;
            --bundle) bundle="$2"; shift 2 ;;
            --bundle=*) bundle="${1#--bundle=}"; shift ;;
            *) shift ;;
        esac
    done
    hh_pop_udid "$@"
    hh_ensure_target

    local out_dir
    out_dir=$(hh_session_path)
    [[ -n "$out_dir" ]] || out_dir="$HARNESS_HOME/crashlogs/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$out_dir/crashlogs"

    local result
    result=$(hh_python "$HARNESS_PY/crashlogs.py" --kind "$HARNESS_KIND" --udid "$HARNESS_UDID" --directory "$out_dir/crashlogs" --mode "$mode" --bundle "$bundle") || { printf '%s\n' "$result"; return 1; }
    printf '%s\n' "$result"
    hh_session_record "log.crashlog" "$result"

}

case "${1:-}" in
    logs)     shift; cmd_logs "$@" ;;
    crashlog) shift; cmd_crashlog "$@" ;;
    *)        hh_die "usage" "Unknown subcommand for log.sh: ${1:-}" "Use: logs | crashlog" ;;
esac
