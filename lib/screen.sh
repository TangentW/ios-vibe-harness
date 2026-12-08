#!/usr/bin/env bash
# Subcommands: screenshot, record start|stop, status-bar
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

cmd_screenshot() {
    hh_pop_udid "$@"
    set -- ${REPLY_ARGS[@]+"${REPLY_ARGS[@]}"}
    local from_file=0 arg
    for arg in "$@"; do
        case "$arg" in --from|--from=*) from_file=1 ;; esac
    done
    local base="" sid_file="" udid="" kind=""
    if [[ "$from_file" -eq 0 ]]; then
        hh_ensure_target
        udid="$HARNESS_UDID"; kind="$HARNESS_KIND"
        base=$(hh_wda_base_url) || true
        sid_file=$(hh_session_id_file)
    fi
    local out_dir result
    out_dir=$(hh_session_path)
    [[ -n "$out_dir" ]] || out_dir="$HARNESS_HOME/screenshots"
    result=$(hh_python "$HARNESS_PY/screenshot.py" --directory "$out_dir" --udid "$udid" --kind "$kind" --base "$base" --session-file "$sid_file" "$@") || { printf '%s\n' "$result"; return 1; }
    printf '%s\n' "$result"
    hh_session_record "screen.shot" "$(printf '%s' "$result" | hh_python -c 'import json,sys;d=json.load(sys.stdin);d.pop("image_base64",None);print(json.dumps(d))')"
}

record_pid_file() {
    echo "$HARNESS_RUNTIME_DIR/record-$1.pid"
}
record_path_file() {
    echo "$HARNESS_RUNTIME_DIR/record-$1.path"
}

cmd_record() {
    local sub="${1:-}"; shift || true
    hh_pop_udid "$@"
    set -- ${REPLY_ARGS[@]+"${REPLY_ARGS[@]}"}
    hh_ensure_target
    case "$sub" in
        start)
            local name=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name) [[ $# -ge 2 ]] || hh_die usage "Missing recording name"; name="$2"; shift 2 ;;
                    --name=*) name="${1#--name=}"; shift ;;
                    *) hh_die usage "Unknown recording option: $1" ;;
                esac
            done

            local pidf; pidf=$(record_pid_file "$HARNESS_UDID")
            if [[ -f "$pidf" ]] && kill -0 "$(cat "$pidf")" 2>/dev/null; then
                hh_die "record_already_running" "A recording is already running (pid $(cat "$pidf"))." "Run 'record stop' first."
            fi

            local out_dir
            out_dir=$(hh_session_path)
            [[ -n "$out_dir" ]] || out_dir="$HARNESS_HOME/recordings"
            mkdir -p "$out_dir"
            local stem="record-$(date +%Y%m%d-%H%M%S)-$$"
            [[ -n "$name" ]] && stem="${name##*/}-$(date +%Y%m%d-%H%M%S)-$$"
            local out_full="$out_dir/${stem}.mp4"

            local capture=(xcrun simctl io "$HARNESS_UDID" recordVideo --codec=h264 --force "$out_full")
            local backend=simctl base=""
            if [[ "$HARNESS_KIND" == "physical" ]]; then
                command -v ffmpeg >/dev/null 2>&1 || hh_die ffmpeg_missing "Physical recording requires FFmpeg" "Install with 'brew install ffmpeg', then run setup and record start."
                if ! base=$(hh_require_wda_base); then
                    printf '%s\n' "$base"
                    return 1
                fi
                backend=wda-mjpeg
                capture=(python3 "$HARNESS_PY/recording.py" run "$out_full" "$base" "$(hh_session_id_file)" "$HARNESS_MJPEG_PORT")
            fi
            : > "$HARNESS_LOG_DIR/record-$HARNESS_UDID.log"
            hh_python "$HARNESS_PY/background.py" start "$pidf" "$HARNESS_LOG_DIR/record-$HARNESS_UDID.log" "${capture[@]}" || hh_die record_start_failed "Could not start recording"
            local pid; pid=$(cat "$pidf")
            echo "$out_full" > "$(record_path_file "$HARNESS_UDID")"
            if [[ "$HARNESS_KIND" == "physical" ]]; then
                local ready
                if ! ready=$(hh_python "$HARNESS_PY/recording.py" wait "$out_full"); then
                    hh_python "$HARNESS_PY/background.py" stop "$pidf" INT || hh_die record_stop_failed "Failed recording did not stop; inspect the recording log"
                    rm -f "$pidf" "$(record_path_file "$HARNESS_UDID")"
                    printf '%s\n' "$ready"
                    return 1
                fi
            else
                sleep 0.5
                if ! kill -0 "$pid" 2>/dev/null; then
                    rm -f "$pidf" "$(record_path_file "$HARNESS_UDID")"
                    hh_die record_start_failed "Recording exited immediately. See $HARNESS_LOG_DIR/record-$HARNESS_UDID.log" "Check simulator connectivity."
                fi
            fi
            hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"record_start","pid":int(sys.argv[1]),"path":sys.argv[2],"backend":sys.argv[3]}))
' "$pid" "$out_full" "$backend"
            hh_session_record "screen.record_start" "$(hh_python -c 'import json,sys;print(json.dumps({"path":sys.argv[1],"backend":sys.argv[2]}))' "$out_full" "$backend")"
            ;;
        stop)
            local pidf pf path pid
            pidf=$(record_pid_file "$HARNESS_UDID")
            pf=$(record_path_file "$HARNESS_UDID")
            [[ -f "$pidf" ]] || hh_die "record_not_running" "No recording in progress." "Run 'record start' first."
            pid=$(cat "$pidf"); path=$(cat "$pf" 2>/dev/null || echo "")
            hh_python "$HARNESS_PY/background.py" stop "$pidf" INT || hh_die record_stop_failed "Recording did not finish within 15 seconds" "Inspect the recording log."
            rm -f "$pidf" "$pf"
            hh_python "$HARNESS_PY/recording.py" validate "$path" || return 1
            hh_session_record "screen.record_stop" "$(hh_python -c 'import json,sys;print(json.dumps({"path":sys.argv[1]}))' "$path")"
            ;;
        *) hh_die "usage" "Unknown record subcommand: $sub" "Usage: record start [--name foo]  OR  record stop" ;;
    esac
}

cmd_status_bar() {
    local sub="${1:-}"; shift || true
    hh_pop_udid "$@"
    hh_ensure_target
    [[ "$HARNESS_KIND" == "simulator" ]] || hh_die "status_bar_simulator_only" "status-bar overrides only work on the simulator." "Use a simulator target."
    case "$sub" in
        clean)
            xcrun simctl status_bar "$HARNESS_UDID" override \
                --time "9:41" --dataNetwork "wifi" --wifiMode "active" --wifiBars 3 \
                --cellularMode "active" --cellularBars 4 --batteryState "charged" --batteryLevel 100 \
                >/dev/null 2>&1 || hh_die "status_bar_failed" "status_bar override failed." "iOS 13+ simulator required."
            hh_python -c 'print("{\"ok\":true,\"action\":\"status_bar_clean\"}")'
            ;;
        reset)
            xcrun simctl status_bar "$HARNESS_UDID" clear >/dev/null 2>&1 || true
            hh_python -c 'print("{\"ok\":true,\"action\":\"status_bar_reset\"}")'
            ;;
        *) hh_die "usage" "Unknown status-bar subcommand: $sub" "Usage: status-bar clean | reset" ;;
    esac
}

case "${1:-}" in
    screenshot) shift; cmd_screenshot "$@" ;;
    record)     shift; cmd_record "$@" ;;
    status-bar) shift; cmd_status_bar "$@" ;;
    *)          hh_die "usage" "Unknown subcommand for screen.sh: ${1:-}" "Use: screenshot | record | status-bar" ;;
esac
