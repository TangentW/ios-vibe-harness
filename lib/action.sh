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
    # Uses cached hh_get_screen_size (no extra HTTP after the first call).
    local x="$1" y="$2"
    local sz w h
    sz=$(hh_get_screen_size)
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
    action_validate_xy "$x" "$y"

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

    hh_python -c 'import json,sys;print(json.dumps({"ok":True,"action":"tap","x":float(sys.argv[1]),"y":float(sys.argv[2])}))' "$x" "$y"
    hh_session_record "action.tap" "{\"x\":$x,\"y\":$y,\"duration\":\"${duration:-}\"}"

    if [[ "$auto_popup" -eq 1 ]]; then
        sleep 0.8
        "$HARNESS_LIB/popup.sh" dismiss --auto >/dev/null 2>&1 || true
    fi
}

cmd_tap_on() {
    # tap-on "<query>" [--region full] [--auto-popup]
    local region="full" auto_popup=0
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --region) region="$2"; shift 2 ;;
            --region=*) region="${1#--region=}"; shift ;;
            --auto-popup) auto_popup=1; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    [[ $# -ge 1 ]] || hh_die "usage" "Missing query" "Usage: tap-on \"<text>\" [--region full] [--auto-popup]"
    local query="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    local scan_out scan_rc=0
    scan_out=$("$HARNESS_LIB/ui.sh" scan --region "$region" --query "$query" --udid "$HARNESS_UDID" 2>/dev/null) || scan_rc=$?
    if [[ "$scan_rc" -ne 0 ]]; then
        # Forward the underlying scan error JSON if it's well-formed.
        if echo "$scan_out" | hh_python -c 'import json,sys
d=json.loads(sys.stdin.read() or "{}")
sys.exit(0 if d.get("error_code") else 1)' 2>/dev/null; then
            echo "$scan_out"
            exit 1
        fi
        hh_die "scan_failed" "scan failed during tap-on" "Run 'screenshot' to diagnose, ensure WDA is up via 'setup'."
    fi

    local count
    count=$(echo "$scan_out" | hh_python -c 'import json,sys;print(len(json.load(sys.stdin).get("elements",[])))')
    if [[ "$count" -eq 0 ]]; then
        hh_die "element_not_found" "No element matched '$query' in region $region." \
               "Run 'screenshot' or 'scan' to inspect; the element may be off-screen — swipe first."
    fi

    # Prefer exact label match if multiple. Frame is [x,y,w,h] (compact schema).
    local picked
    picked=$(echo "$scan_out" | hh_python -c '
import json,sys
q=sys.argv[1].strip().lower()
els=json.load(sys.stdin)["elements"]
def score(e):
    fields=[(e.get(k) or "").lower() for k in ("label","name","value")]
    if q in fields: return 0
    if any(q==f.strip() for f in fields): return 1
    if any(q in f for f in fields): return 2
    return 9
def area(e):
    f=e["frame"]
    return f[2]*f[3] if isinstance(f,list) else f["w"]*f["h"]
els.sort(key=lambda e:(score(e),-area(e)))
print(json.dumps(els[0]))
' "$query")
    local x y
    x=$(echo "$picked" | hh_python -c '
import json,sys
e=json.load(sys.stdin)
c=e["center"]
print(c[0] if isinstance(c,list) else c["x"])
')
    y=$(echo "$picked" | hh_python -c '
import json,sys
e=json.load(sys.stdin)
c=e["center"]
print(c[1] if isinstance(c,list) else c["y"])
')

    local args=("$x" "$y" --udid "$HARNESS_UDID")
    [[ "$auto_popup" -eq 1 ]] && args+=(--auto-popup)
    cmd_tap "${args[@]}"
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
    sz=$(hh_get_screen_size)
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
    action_validate_xy "$x1" "$y1"
    action_validate_xy "$x2" "$y2"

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
print(json.dumps({"ok":True,"action":"type","text":t if len(t)<=80 else t[:77]+"..."}))
' "$text"
    hh_session_record "action.type" "$(hh_python -c 'import json,sys;print(json.dumps({"len":len(sys.argv[1])}))' "$text")"
}

cmd_clear_text() {
    hh_pop_udid "$@"
    hh_ensure_target
    # Long press → Select All → Delete
    # Try WDA's /clear endpoint first via the focused element source.
    local sid_file; sid_file=$(hh_session_id_file)
    local base
    if ! base=$(hh_require_wda_base); then
        printf '%s\n' "$base"
        exit 1
    fi
    local active
    active=$(hh_python "$HARNESS_PY/wda_request.py" "$base" GET "/session/{session}/element/active" \
        --session-file "$sid_file" --ensure-session --timeout 10 2>/dev/null || true)
    local elid
    elid=$(echo "$active" | hh_python -c '
import json,sys
try:
    d=json.load(sys.stdin)
    v=d.get("value",{})
    print(v.get("ELEMENT") or v.get("element-6066-11e4-a52e-4f735466cecf") or "")
except Exception:
    print("")
' 2>/dev/null || true)
    if [[ -n "$elid" ]]; then
        hh_python "$HARNESS_PY/wda_request.py" "$base" POST "/session/{session}/element/${elid}/clear" \
            --session-file "$sid_file" --ensure-session --timeout 10 >/dev/null 2>&1 \
            && { hh_python -c 'print("{\"ok\":true,\"action\":\"clear-text\"}")'; return 0; }
    fi
    # Fallback: send a lot of backspaces.
    local body
    body=$(hh_python -c '
import json
print(json.dumps({"value":["\ue003"]*64}))
')
    action_post "/session/{session}/wda/keys" "$body"
    hh_python -c 'print("{\"ok\":true,\"action\":\"clear-text\",\"method\":\"backspace_fallback\"}")'
    hh_session_record "action.clear_text" "{}"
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
        SIRI) lower="siri" ;;
        APPLE_PAY) lower="applePay" ;;
        *) hh_die "usage" "Unknown button: $btn" "Use HOME|LOCK|SIDE_BUTTON|VOLUME_UP|VOLUME_DOWN|SIRI|APPLE_PAY" ;;
    esac
    local body
    body=$(hh_python -c 'import json,sys;print(json.dumps({"name":sys.argv[1]}))' "$lower")
    action_post "/session/{session}/wda/pressButton" "$body"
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
