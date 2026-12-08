#!/usr/bin/env bash
# Subcommands: tap, tap-on, swipe, type, clear-text, button, key
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

action_post() {
    # action_post <path> <body_json>
    # On success: silent (success output suppressed).
    # On failure: emits the structured error JSON on stdout and exits the
    # script with code 1 (since this is a fatal action error).
    local path="$1" body="$2"
    local base
    if ! base=$(hh_require_wda_base); then
        printf '%s\n' "$base"
        exit 1
    fi
    local sid_file; sid_file=$(hh_session_id_file)
    local resp rc=0
    resp=$(hh_python "$HARNESS_PY/wda_request.py" "$base" POST "$path" \
        --body-json "$body" \
        --session-file "$sid_file" --ensure-session --timeout 30) || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        printf '%s\n' "$resp"
        exit 1
    fi
}

action_validate_xy() {
    # action_validate_xy <x> <y>
    # Read current geometry; callers can reuse one reading within a gesture.
    local x="$1" y="$2"
    local sz w h
    sz="${3:-}"
    if [[ -z "$sz" ]]; then
        sz=$(hh_get_screen_size) || { printf '%s\n' "$sz"; return 1; }
    fi
    w=${sz% *}; h=${sz#* }
    if hh_python -c '
import sys
x,y,w,h=float(sys.argv[1]),float(sys.argv[2]),int(sys.argv[3]),int(sys.argv[4])
sys.exit(0 if (0<=x<=w and 0<=y<=h) else 1)
' "$x" "$y" "$w" "$h"; then
        return 0
    fi
    hh_die "coordinate_oob" "Coordinate ($x,$y) is outside screen ${w}x${h}." \
           "Use 'screen-size' to verify; remember WDA expects points (not pixels)."
}

cmd_tap() {
    # tap <x> <y> [--duration s] [--auto-popup]
    local duration="" auto_popup=0
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --duration) duration="$2"; shift 2 ;;
            --duration=*) duration="${1#--duration=}"; shift ;;
            --auto-popup) auto_popup=1; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    [[ $# -ge 2 ]] || hh_die "usage" "Missing x/y" "Usage: tap <x> <y> [--duration 0.4] [--auto-popup]"
    local x="$1" y="$2"
    hh_pop_udid "${@:3}"
    hh_ensure_target
    action_validate_xy "$x" "$y" || return $?

    local body
    if [[ -n "$duration" ]]; then
        # Use touchAndHold for held tap.
        body=$(hh_python -c 'import json,sys
print(json.dumps({"x":float(sys.argv[1]),"y":float(sys.argv[2]),"duration":float(sys.argv[3])}))
' "$x" "$y" "$duration")
        action_post "/session/{session}/wda/touchAndHold" "$body"
    else
        body=$(hh_python -c 'import json,sys
x,y=float(sys.argv[1]),float(sys.argv[2])
print(json.dumps({"actions":[{"type":"pointer","id":"finger1","parameters":{"pointerType":"touch"},"actions":[
    {"type":"pointerMove","duration":0,"x":x,"y":y},
    {"type":"pointerDown","button":0},
    {"type":"pause","duration":80},
    {"type":"pointerUp","button":0}
]}]}))
' "$x" "$y")
        action_post "/session/{session}/actions" "$body"
    fi

    hh_session_record "action.tap" "{\"x\":$x,\"y\":$y,\"duration\":\"${duration:-}\"}"
    if [[ "$auto_popup" -eq 1 ]]; then
        sleep 0.8
        "$HARNESS_LIB/popup.sh" dismiss --auto --udid "$HARNESS_UDID" >/dev/null || { hh_emit_err popup_after_tap_failed "Tap succeeded, but popup handling failed. Observe before retrying."; return 1; }
    fi
    hh_python -c 'import json,sys;print(json.dumps({"ok":True,"action":"tap","x":float(sys.argv[1]),"y":float(sys.argv[2])}))' "$x" "$y"

}

cmd_tap_on() {
    local auto_popup=0 args=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto-popup) auto_popup=1; shift ;;
            *) args+=("$1"); shift ;;
        esac
    done
    local result
    result=$("$HARNESS_LIB/ui.sh" tap-on ${args[@]+"${args[@]}"}) || { printf '%s\n' "$result"; return 1; }
    if [[ "$auto_popup" -eq 1 ]]; then
        "$HARNESS_LIB/popup.sh" dismiss --auto >/dev/null || { hh_emit_err popup_after_tap_failed "Tap succeeded, but popup handling failed. Observe before retrying."; return 1; }
    fi
    printf '%s\n' "$result"
}

cmd_swipe() {
    # swipe <x1> <y1> <x2> <y2> [--duration s]
    # OR: swipe up|down|left|right
    local duration="0.25"
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --duration) duration="$2"; shift 2 ;;
            --duration=*) duration="${1#--duration=}"; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}

    hh_pop_udid "$@"
    hh_ensure_target

    local sz w h
    sz=$(hh_get_screen_size) || { printf '%s\n' "$sz"; return 1; }
    w=${sz% *}; h=${sz#* }
    set -- ${REPLY_ARGS[@]+"${REPLY_ARGS[@]}"}

    local x1 y1 x2 y2
    case "${1:-}" in
        up)    x1=$((w/2)); y1=$((h*4/5)); x2=$((w/2)); y2=$((h/5)) ;;
        down)  x1=$((w/2)); y1=$((h/5));   x2=$((w/2)); y2=$((h*4/5)) ;;
        left)  x1=$((w*4/5)); y1=$((h/2)); x2=$((w/5));  y2=$((h/2)) ;;
        right) x1=$((w/5));   y1=$((h/2)); x2=$((w*4/5)); y2=$((h/2)) ;;
        *)
            [[ $# -ge 4 ]] || hh_die "usage" "swipe needs <x1> <y1> <x2> <y2> or a direction" "Usage: swipe <x1> <y1> <x2> <y2> [--duration s]  OR  swipe up|down|left|right"
            x1="$1"; y1="$2"; x2="$3"; y2="$4"
            ;;
    esac
    action_validate_xy "$x1" "$y1" "$sz" || return $?
    action_validate_xy "$x2" "$y2" "$sz" || return $?

    local ms
    ms=$(hh_python -c 'import sys;print(int(float(sys.argv[1])*1000))' "$duration")
    local body
    body=$(hh_python -c '
import json,sys
x1,y1,x2,y2,ms=map(float,sys.argv[1:6])
print(json.dumps({"actions":[{"type":"pointer","id":"finger1","parameters":{"pointerType":"touch"},"actions":[
    {"type":"pointerMove","duration":0,"x":x1,"y":y1},
    {"type":"pointerDown","button":0},
    {"type":"pointerMove","duration":int(ms),"x":x2,"y":y2,"origin":"viewport"},
    {"type":"pointerUp","button":0}
]}]}))
' "$x1" "$y1" "$x2" "$y2" "$ms")
    action_post "/session/{session}/actions" "$body"
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"swipe","from":[float(sys.argv[1]),float(sys.argv[2])],"to":[float(sys.argv[3]),float(sys.argv[4])],"duration_s":float(sys.argv[5])}))
' "$x1" "$y1" "$x2" "$y2" "$duration"
    hh_session_record "action.swipe" "{\"from\":[$x1,$y1],\"to\":[$x2,$y2]}"
}

cmd_type() {
    local submit=0
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --submit) submit=1; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    [[ $# -ge 1 ]] || hh_die "usage" "Missing text" "Usage: type \"<text>\" [--submit]"
    local text="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    # WDA accepts {value:[char,char,...]}. We escape three things:
    #   \n   -> literal newline (U+000A)  — multi-line text fields treat it as
    #          newline insertion. We deliberately do NOT translate to W3C
    #          RETURN (\uE006) because on iOS that's stored as a private-use
    #          glyph in many text views (renders as a box character). For
    #          form-submit semantics, callers should use --submit explicitly.
    #   \t   -> literal tab (U+0009).
    #   --submit  -> after the text, also send \uE006 (RETURN) to trigger
    #                "submit" / "next field" / "search" actions.
    local body
    body=$(hh_python -c '
import json,sys
s=sys.argv[1]
out=[]
i=0
while i<len(s):
    if s[i:i+2]=="\\n":
        out.append("\n"); i+=2
    elif s[i:i+2]=="\\t":
        out.append("\t"); i+=2
    else:
        out.append(s[i]); i+=1
if sys.argv[2]=="1":
    out.append("\ue006")
print(json.dumps({"value":out}))
' "$text" "$submit")
    action_post "/session/{session}/wda/keys" "$body"
    hh_python -c '
import json,sys
t=sys.argv[1]
print(json.dumps({"ok":True,"action":"type","length":len(t)}))
' "$text"
    hh_session_record "action.type" "$(hh_python -c 'import json,sys;print(json.dumps({"len":len(sys.argv[1])}))' "$text")"
}

cmd_clear_text() {
    "$HARNESS_LIB/ui.sh" clear-text "$@"
}

cmd_button() {
    [[ $# -ge 1 ]] || hh_die "usage" "Missing button" "Usage: button HOME|LOCK|SIDE_BUTTON|VOLUME_UP|VOLUME_DOWN|SIRI|APPLE_PAY"
    local btn="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    local lower
    case "$btn" in
        HOME) lower="home" ;;
        LOCK|SIDE_BUTTON) lower="lock" ;;
        VOLUME_UP) lower="volumeUp" ;;
        VOLUME_DOWN) lower="volumeDown" ;;
        SIRI|APPLE_PAY) hh_die button_unsupported "$btn is not supported by the WDA button API" ;;
        *) hh_die "usage" "Unknown button: $btn" "Use HOME|LOCK|SIDE_BUTTON|VOLUME_UP|VOLUME_DOWN|SIRI|APPLE_PAY" ;;
    esac
    local body
    body=$(hh_python -c 'import json,sys;print(json.dumps({"name":sys.argv[1]}))' "$lower")
    if [[ "$lower" == lock ]]; then
        action_post "/session/{session}/wda/lock" '{}'
    else
        action_post "/session/{session}/wda/pressButton" "$body"
    fi
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"button","button":sys.argv[1]}))
' "$btn"
    hh_session_record "action.button" "{\"button\":\"$btn\"}"
}

case "${1:-}" in
    tap)        shift; cmd_tap "$@" ;;
    tap-on)     shift; cmd_tap_on "$@" ;;
    swipe)      shift; cmd_swipe "$@" ;;
    type)       shift; cmd_type "$@" ;;
    clear-text) shift; cmd_clear_text "$@" ;;
    button)     shift; cmd_button "$@" ;;
    *)          hh_die "usage" "Unknown subcommand for action.sh: ${1:-}" "Use: tap | tap-on | swipe | type | clear-text | button" ;;
esac
