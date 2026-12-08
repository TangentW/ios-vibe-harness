#!/usr/bin/env bash
# Subcommands: devices, use, current
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

device_list_json() {
    hh_python "$HARNESS_PY/devices.py" --compact
}

cmd_devices() {
    local args=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --compact) args+=(--compact); shift ;;
            --pretty) shift ;;
            --wait) args+=(--wait "${2%s}"); shift 2 ;;
            --wait=*) local secs="${1#*=}"; args+=(--wait "${secs%s}"); shift ;;
            *) hh_die usage "Unknown devices option: $1" ;;
        esac
    done
    hh_python "$HARNESS_PY/devices.py" ${args[@]+"${args[@]}"}
}

cmd_current() {
    local udid kind name session
    udid=$(hh_state_get "current_udid")
    kind=$(hh_state_get "current_kind")
    name=$(hh_state_get "current_name")
    session=$(hh_state_get "current_session_path")
    hh_python -c '
import json,sys
print(json.dumps({
    "ok": True,
    "udid": sys.argv[1] or None,
    "kind": sys.argv[2] or None,
    "name": sys.argv[3] or None,
    "session_path": sys.argv[4] or None,
}, indent=2))
' "$udid" "$kind" "$name" "$session"
}

cmd_use() {
    local target="${1:-}"
    [[ -n "$target" ]] || hh_die "usage" "Missing argument" "Usage: ios-harness use <udid|auto>"

    local list
    list=$(device_list_json) || { printf '%s\n' "$list"; return 1; }
    if [[ "$target" == "auto" ]]; then
        local pick
        pick=$(echo "$list" | hh_python -c '
import json,sys
d=json.load(sys.stdin)
all_=[(s,"simulator") for s in d["simulators"]]+[(p,"physical") for p in d["physical"]]
if len(all_)==0:
    print(json.dumps({"err":"no_target"}))
elif len(all_)>1:
    print(json.dumps({"err":"target_ambiguous","candidates":[{"udid":x[0]["udid"],"kind":x[1],"name":x[0].get("name")} for x in all_]}))
else:
    e,k=all_[0]
    print(json.dumps({"udid":e["udid"],"kind":k,"name":e.get("name","")}))
')
        local err
        err=$(echo "$pick" | hh_python -c 'import json,sys;print(json.load(sys.stdin).get("err",""))')
        if [[ "$err" == "no_target" ]]; then
            hh_die "no_target" "No simulators booted and no physical iPhone connected." \
                "Boot a simulator (open Simulator.app or 'xcrun simctl boot <name>') or plug in your iPhone."
        fi
        if [[ "$err" == "target_ambiguous" ]]; then
            local cands
            cands=$(echo "$pick" | hh_python -c 'import json,sys;print(json.dumps(json.load(sys.stdin)["candidates"]))')
            hh_python -c '
import json,sys
out={"ok":False,"error_code":"target_ambiguous","message":"Multiple devices found. Pick one with: ios-harness use <udid>","candidates":json.loads(sys.argv[1])}
print(json.dumps(out,indent=2))
' "$cands"
            exit 1
        fi
        target=$(echo "$pick" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["udid"])')
    fi

    # Find the chosen target in the list.
    local entry
    entry=$(echo "$list" | hh_python -c '
import json,sys
d=json.load(sys.stdin)
udid=sys.argv[1]
for s in d["simulators"]:
    if s["udid"]==udid:
        print(json.dumps({"udid":udid,"kind":"simulator","name":s.get("name","")}))
        sys.exit(0)
for p in d["physical"]:
    if p["udid"]==udid:
        print(json.dumps({"udid":udid,"kind":"physical","name":p.get("name","")}))
        sys.exit(0)
print(json.dumps({}))
' "$target")
    local kind name
    kind=$(echo "$entry" | hh_python -c 'import json,sys;print(json.load(sys.stdin).get("kind",""))')
    name=$(echo "$entry" | hh_python -c 'import json,sys;print(json.load(sys.stdin).get("name",""))')

    if [[ -z "$kind" ]]; then
        # Allow free-form udids — assume by shape.
        if hh_is_physical_udid "$target"; then
            kind="physical"
            name="iPhone (offline)"
        else
            kind="simulator"
            name="Simulator (not booted)"
        fi
        hh_warn "Target '$target' not found in current device list — saved anyway. Boot/connect it before running other commands."
    fi

    hh_state_set "current_udid" "$target"
    hh_state_set "current_kind" "$kind"
    hh_state_set "current_name" "$name"

    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"udid":sys.argv[1],"kind":sys.argv[2],"name":sys.argv[3]},indent=2))
' "$target" "$kind" "$name"
}

case "${1:-}" in
    devices) shift; cmd_devices "$@" ;;
    use)     shift; cmd_use "$@" ;;
    current) shift; cmd_current "$@" ;;
    *)       hh_die "usage" "Unknown subcommand for device.sh: ${1:-}" "Use: devices | use | current" ;;
esac
