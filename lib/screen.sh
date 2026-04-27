#!/usr/bin/env bash
# Subcommands: screenshot, record start|stop, status-bar
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

screenshot_via_wda() {
    # Echoes binary PNG bytes on stdout via base64 → output file.
    local out="$1"
    local base
    if ! base=$(hh_require_wda_base); then
        printf '%s\n' "$base"
        exit 1
    fi
    local sid_file; sid_file=$(hh_session_id_file)
    hh_python "$HARNESS_PY/wda_request.py" "$base" GET "/session/{session}/screenshot" \
        --session-file "$sid_file" --ensure-session --timeout 20 \
        | hh_python -c '
import base64,json,sys
d=json.load(sys.stdin)
b=d.get("value")
if not b:
    print("ERR no value", file=sys.stderr); sys.exit(1)
sys.stdout.buffer.write(base64.b64decode(b))
' > "$out"
    [[ -s "$out" ]]
}

screenshot_via_simctl() {
    # Faster alternative for simulators only.
    local udid="$1" out="$2"
    xcrun simctl io "$udid" screenshot --type=png "$out" >/dev/null 2>&1
    [[ -s "$out" ]]
}

cmd_screenshot() {
    # Defaults are tuned for AI context economy AND human inspection:
    #   * Always save the full-res PNG to disk (humans / vision steps look at this)
    #   * DO NOT save a small variant by default — it confuses humans / IDE
    #     preview panes that auto-pick the smaller file. Pass --small or
    #     --inline to get the JPEG thumbnail.
    #   * --inline embeds a small base64 payload (default JPEG q70 @ 1/2 scale,
    #     hard-capped at 200 KB)
    local name="" inline=0 want_small=0 noresize=0
    local inline_format="jpeg"   # png | jpeg
    local inline_quality=70      # 1..100, jpeg only
    local inline_scale=2         # divisor: 2 means 1/2 of pixel dims
    local inline_max_bytes=200000
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --name) name="$2"; shift 2 ;;
            --name=*) name="${1#--name=}"; shift ;;
            --inline) inline=1; want_small=1; shift ;;
            --small) want_small=1; shift ;;
            --no-small) want_small=0; noresize=1; shift ;;
            --no-resize) noresize=1; want_small=0; shift ;;
            --inline-format) inline_format="$2"; shift 2 ;;
            --inline-format=*) inline_format="${1#--inline-format=}"; shift ;;
            --inline-quality) inline_quality="$2"; shift 2 ;;
            --inline-quality=*) inline_quality="${1#--inline-quality=}"; shift ;;
            --inline-scale) inline_scale="$2"; shift 2 ;;
            --inline-scale=*) inline_scale="${1#--inline-scale=}"; shift ;;
            --inline-max) inline_max_bytes="$2"; shift 2 ;;
            --inline-max=*) inline_max_bytes="${1#--inline-max=}"; shift ;;
            *) shift ;;
        esac
    done
    hh_pop_udid "$@"
    hh_ensure_target

    local ts; ts=$(date +"%Y%m%d-%H%M%S")
    local stem="screenshot-${ts}"
    [[ -n "$name" ]] && stem="${name}-${ts}"
    local out_dir
    out_dir=$(hh_session_path)
    [[ -n "$out_dir" ]] || out_dir="$HARNESS_HOME/screenshots"
    mkdir -p "$out_dir"
    local out_full="$out_dir/${stem}.png"

    local got=0
    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        if screenshot_via_simctl "$HARNESS_UDID" "$out_full"; then
            got=1
        fi
    fi
    if [[ "$got" -eq 0 ]]; then
        if ! screenshot_via_wda "$out_full"; then
            hh_die "screenshot_failed" "Failed to capture screenshot." \
                   "If physical device: run 'setup' (and unlock the iPhone). If simulator: verify it's booted with 'devices'."
        fi
    fi

    local sw sh
    sw=$(sips -g pixelWidth "$out_full" 2>/dev/null | awk '/pixelWidth/{print $2}')
    sh=$(sips -g pixelHeight "$out_full" 2>/dev/null | awk '/pixelHeight/{print $2}')
    sw=${sw:-0}; sh=${sh:-0}

    # Optional small variant — only generated when --inline or --small is set,
    # so plain `screenshot` leaves only one file (the full-res PNG) on disk
    # and IDE preview panes don't accidentally surface a tiny thumbnail.
    local small=""
    if [[ "$want_small" -eq 1 ]] && [[ "$noresize" -eq 0 ]] && [[ "$sw" -gt 0 ]] && [[ "$inline_scale" -gt 0 ]]; then
        local tw th
        tw=$((sw / inline_scale)); th=$((sh / inline_scale))
        local out_small="${out_full%.png}-sm.${inline_format}"
        if [[ "$inline_format" == "jpeg" ]] || [[ "$inline_format" == "jpg" ]]; then
            sips -s format jpeg -s formatOptions "$inline_quality" \
                 --resampleWidth "$tw" --resampleHeight "$th" \
                 "$out_full" --out "$out_small" >/dev/null 2>&1 \
                && small="$out_small"
        else
            sips --resampleWidth "$tw" --resampleHeight "$th" \
                 "$out_full" --out "$out_small" >/dev/null 2>&1 \
                && small="$out_small"
        fi
    fi

    local result_path="$out_full"
    local small_size=0
    [[ -n "$small" ]] && small_size=$(stat -f%z "$small" 2>/dev/null || echo 0)

    if [[ "$inline" -eq 1 ]]; then
        local source="${small:-$out_full}"
        local source_size=$small_size
        [[ "$source_size" -eq 0 ]] && source_size=$(stat -f%z "$source" 2>/dev/null || echo 0)
        if [[ "$source_size" -gt "$inline_max_bytes" ]]; then
            # Refuse to inline a huge image; tell the AI the path is on disk.
            hh_python -c '
import json,sys
print(json.dumps({
    "ok": True,
    "path": sys.argv[1],
    "path_small": sys.argv[2] or None,
    "size": [int(sys.argv[3]), int(sys.argv[4])],
    "small_bytes": int(sys.argv[5]),
    "inline_dropped": True,
    "warning": "Inline payload would be %d bytes, exceeds --inline-max %d. Re-run with --inline-quality lower or read the file on disk." % (int(sys.argv[5]), int(sys.argv[6]))
}, separators=(",",":")))
' "$out_full" "$small" "$sw" "$sh" "$source_size" "$inline_max_bytes"
        else
            local b64
            b64=$(base64 < "$source" | tr -d '\n')
            local mime="image/png"
            if [[ "$source" == *.jpeg ]] || [[ "$source" == *.jpg ]]; then
                mime="image/jpeg"
            fi
            hh_python -c '
import json,sys
print(json.dumps({
    "ok": True,
    "path": sys.argv[1],
    "path_small": sys.argv[2] or None,
    "size": [int(sys.argv[3]), int(sys.argv[4])],
    "small_bytes": int(sys.argv[5]),
    "image_base64": sys.argv[6],
    "mime": sys.argv[7],
}, separators=(",",":")))
' "$out_full" "$small" "$sw" "$sh" "$source_size" "$b64" "$mime"
        fi
    else
        hh_python -c '
import json,sys
print(json.dumps({
    "ok": True,
    "path": sys.argv[1],
    "path_small": sys.argv[2] or None,
    "size": [int(sys.argv[3]), int(sys.argv[4])],
    "small_bytes": int(sys.argv[5]),
}, separators=(",",":")))
' "$out_full" "$small" "$sw" "$sh" "$small_size"
    fi
    hh_session_record "screen.shot" "{\"path\":\"$out_full\"}"
}

record_pid_file() {
    echo "$HARNESS_RUNTIME_DIR/record-$1.pid"
}
record_path_file() {
    echo "$HARNESS_RUNTIME_DIR/record-$1.path"
}

cmd_record() {
    local sub="${1:-}"; shift || true
    case "$sub" in
        start)
            local name=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name) name="$2"; shift 2 ;;
                    --name=*) name="${1#--name=}"; shift ;;
                    *) shift ;;
                esac
            done
            hh_pop_udid "$@"
            hh_ensure_target

            if [[ "$HARNESS_KIND" != "simulator" ]]; then
                hh_die "record_unsupported_device" \
                       "Screen recording on physical iPhone is not supported by WDA directly." \
                       "Use QuickTime Player (File → New Movie Recording → camera dropdown → your iPhone) for now. Simulator recording works."
            fi

            local pidf; pidf=$(record_pid_file "$HARNESS_UDID")
            if [[ -f "$pidf" ]] && kill -0 "$(cat "$pidf")" 2>/dev/null; then
                hh_die "record_already_running" "A recording is already running (pid $(cat "$pidf"))." "Run 'record stop' first."
            fi

            local out_dir
            out_dir=$(hh_session_path)
            [[ -n "$out_dir" ]] || out_dir="$HARNESS_HOME/recordings"
            mkdir -p "$out_dir"
            local stem="record-$(date +%Y%m%d-%H%M%S)"
            [[ -n "$name" ]] && stem="${name}-$(date +%Y%m%d-%H%M%S)"
            local out_full="$out_dir/${stem}.mp4"

            xcrun simctl io "$HARNESS_UDID" recordVideo --codec=h264 --force "$out_full" >"$HARNESS_LOG_DIR/record-$HARNESS_UDID.log" 2>&1 &
            local pid=$!
            echo "$pid" > "$pidf"
            echo "$out_full" > "$(record_path_file "$HARNESS_UDID")"
            sleep 0.5
            if ! kill -0 "$pid" 2>/dev/null; then
                hh_die "record_start_failed" "recordVideo died immediately. See $HARNESS_LOG_DIR/record-$HARNESS_UDID.log" \
                       "Make sure the simulator is booted and the codec is supported."
            fi
            hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"record_start","pid":int(sys.argv[1]),"path":sys.argv[2]}))
' "$pid" "$out_full"
            hh_session_record "screen.record_start" "{\"path\":\"$out_full\"}"
            ;;
        stop)
            hh_pop_udid "$@"
            hh_ensure_target
            local pidf pf path pid
            pidf=$(record_pid_file "$HARNESS_UDID")
            pf=$(record_path_file "$HARNESS_UDID")
            [[ -f "$pidf" ]] || hh_die "record_not_running" "No recording in progress." "Run 'record start' first."
            pid=$(cat "$pidf"); path=$(cat "$pf" 2>/dev/null || echo "")
            kill -INT "$pid" 2>/dev/null || true
            local i=0
            while kill -0 "$pid" 2>/dev/null; do
                sleep 0.4
                i=$((i+1))
                [[ $i -gt 20 ]] && { kill -9 "$pid" 2>/dev/null || true; break; }
            done
            rm -f "$pidf" "$pf"
            hh_python -c '
import json,sys,os
p=sys.argv[1]
ok=os.path.exists(p) and os.path.getsize(p)>0
print(json.dumps({"ok":ok,"action":"record_stop","path":p,"size":os.path.getsize(p) if os.path.exists(p) else 0}))
' "$path"
            hh_session_record "screen.record_stop" "{\"path\":\"$path\"}"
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
