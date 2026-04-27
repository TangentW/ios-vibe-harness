#!/usr/bin/env bash
# Subcommands: logs (stream/print) and crashlog (pull)
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

cmd_logs() {
    # Default cap is 100 lines (was 200). For long captures use --follow which
    # streams to a file in the session and only returns the path.
    local bundle="" since="" follow=0 max_lines=100 grep_pat=""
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
            local pred=""
            [[ -n "$bundle" ]] && pred="--predicate \"subsystem == '$bundle' OR processImagePath CONTAINS '$bundle'\""
            nohup bash -c "xcrun simctl spawn $HARNESS_UDID log stream --style compact $pred" >>"$logf" 2>&1 &
            local pid=$!
            echo "$pid" > "$pidf"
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
        out=$(xcrun simctl spawn "$HARNESS_UDID" log show --style compact ${since_arg[@]+"${since_arg[@]}"} ${pred[@]+"${pred[@]}"} 2>/dev/null)
        if [[ -n "$grep_pat" ]]; then
            out=$(printf '%s\n' "$out" | grep -E "$grep_pat" || true)
        fi
        out=$(printf '%s\n' "$out" | tail -n "$max_lines")
        # Compact JSON; line count returned so the AI can decide if it needs more.
        printf '%s\n' "$out" | hh_python -c '
import json,sys
text=sys.stdin.read()
lines=text.splitlines()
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
            nohup idevicesyslog "${args[@]}" >>"$logf" 2>&1 &
            local pid=$!
            echo "$pid" > "$pidf"
            hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"log_follow","pid":int(sys.argv[1]),"path":sys.argv[2]}))
' "$pid" "$logf"
            return 0
        fi
        local args=(-u "$HARNESS_UDID")
        [[ -n "$bundle" ]] && args+=(-p "$bundle")
        local raw
        raw=$(hh_with_timeout 5 idevicesyslog "${args[@]}" 2>/dev/null || true)
        if [[ -n "$grep_pat" ]]; then
            raw=$(printf '%s\n' "$raw" | grep -E "$grep_pat" || true)
        fi
        printf '%s\n' "$raw" | tail -n "$max_lines" \
            | hh_python -c '
import json,sys
lines=sys.stdin.read().splitlines()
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

    local copied=()
    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        # Simulator crashes go to ~/Library/Logs/DiagnosticReports/.
        local src="$HOME/Library/Logs/DiagnosticReports"
        if [[ ! -d "$src" ]]; then
            hh_python -c 'print("{\"ok\":true,\"crashes\":[]}")'
            return 0
        fi
        local files
        if [[ -n "$bundle" ]]; then
            files=$(ls -t "$src" 2>/dev/null | grep -i -E "\\.ips$|\\.crash$" | head -100 \
                    | while read f; do
                        if grep -l "$bundle" "$src/$f" >/dev/null 2>&1; then echo "$f"; fi
                    done)
        else
            files=$(ls -t "$src" 2>/dev/null | grep -i -E "\\.ips$|\\.crash$" | head -100)
        fi
        local count=0
        for f in $files; do
            cp "$src/$f" "$out_dir/crashlogs/" 2>/dev/null || continue
            copied+=("$out_dir/crashlogs/$f")
            count=$((count+1))
            if [[ "$mode" == "latest" ]] && [[ $count -ge 1 ]]; then break; fi
            if [[ "$mode" == "latest" ]] && [[ $count -ge 3 ]]; then break; fi
        done
    else
        # Physical device: use devicectl to copy crash logs.
        if xcrun --find devicectl >/dev/null 2>&1; then
            xcrun devicectl device process list --device "$HARNESS_UDID" --json-output /dev/stdout >/dev/null 2>&1 || true
            # devicectl crashlog APIs are limited. Use Xcode's "Window → Devices and Simulators" path manually.
            # Fallback: fetch via /var/mobile/Library/Logs/CrashReporter through devicectl device copy.
            xcrun devicectl device fetchAllCrashLogs --device "$HARNESS_UDID" --output "$out_dir/crashlogs" >/dev/null 2>&1 || true
        fi
        # Walk what we got.
        while IFS= read -r f; do
            copied+=("$f")
        done < <(find "$out_dir/crashlogs" -type f 2>/dev/null)
    fi

    hh_python -c '
import json, os, sys
files = sys.argv[2:]
folder = sys.argv[1] or None
print(json.dumps(
    {"ok": True, "count": len(files), "files": files, "folder": folder if files else None},
    separators=(",", ":")
))
' "$out_dir/crashlogs" ${copied[@]+"${copied[@]}"}
    hh_session_record "log.crashlog" "$(hh_python -c '
import json,sys
print(json.dumps({"count":len(sys.argv)-1,"files":list(sys.argv[1:])}))
' ${copied[@]+"${copied[@]}"})"
}

case "${1:-}" in
    logs)     shift; cmd_logs "$@" ;;
    crashlog) shift; cmd_crashlog "$@" ;;
    *)        hh_die "usage" "Unknown subcommand for log.sh: ${1:-}" "Use: logs | crashlog" ;;
esac
