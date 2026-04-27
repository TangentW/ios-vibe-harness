#!/usr/bin/env bash
# Subcommands: devices, use, current
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

device_list_json() {
    # List booted simulators + connected physical devices, normalized.
    local sim_json="[]" phys_json="[]"

    if xcrun simctl help >/dev/null 2>&1; then
        sim_json=$(xcrun simctl list devices booted -j 2>/dev/null \
            | hh_python -c '
import json,sys
raw=sys.stdin.read() or "{}"
try:
    j=json.loads(raw)
except Exception:
    j={}
out=[]
for runtime,devs in j.get("devices",{}).items():
    for d in devs:
        if d.get("state")=="Booted":
            out.append({
                "udid": d.get("udid"),
                "name": d.get("name"),
                "kind": "simulator",
                "runtime": runtime,
                "state": d.get("state"),
            })
print(json.dumps(out))
' 2>/dev/null)
        sim_json="${sim_json:-[]}"
    fi

    if xcrun --find devicectl >/dev/null 2>&1; then
        phys_json=$(hh_with_timeout 8 xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null \
            | hh_python -c '
import json,sys
raw=sys.stdin.read()
s=raw.find("{")
if s<0:
    print("[]"); sys.exit(0)
try:
    j=json.loads(raw[s:])
except Exception:
    print("[]"); sys.exit(0)
devs=j.get("result",{}).get("devices",[])
out=[]
for d in devs:
    hw=d.get("hardwareProperties",{})
    cp=d.get("connectionProperties",{})
    dp=d.get("deviceProperties",{})
    udid=hw.get("udid") or d.get("identifier")
    if not udid: continue
    transport=cp.get("transportType","unknown")
    plat=hw.get("platform","")
    if plat and "iOS" not in plat and "iPhone" not in plat and "iPad" not in plat:
        continue
    out.append({
        "udid": udid,
        "name": dp.get("name") or "iPhone",
        "kind": "physical",
        "model": hw.get("marketingName") or hw.get("productType") or "iPhone",
        "connection": "usb" if transport=="wired" else ("wifi" if transport=="localNetwork" else transport),
        "developer_mode": dp.get("developerModeStatus")=="enabled",
        "tunnel_ip": cp.get("tunnelIPAddress"),
        "platform": plat or "iOS",
    })
print(json.dumps(out))
' 2>/dev/null)
        phys_json="${phys_json:-[]}"
    fi

    # Compact by default — devices is a small payload but still strip null fields.
    # When nothing is found, attach a `hint` so the AI/user can self-diagnose
    # without having to read troubleshooting docs.
    hh_python -c '
import json,sys
def clean(d):
    return {k:v for k,v in d.items() if v not in (None, "", "unknown")}
sims=[clean(s) for s in json.loads(sys.argv[1])]
phys=[clean(p) for p in json.loads(sys.argv[2])]
out={"ok":True,"simulators":sims,"physical":phys}
if not sims and not phys:
    out["hint"]=(
        "No devices found. If `xcrun devicectl list devices` works in a normal terminal but ios-harness returns empty here, "
        "your AI agent is most likely running in a sandbox that blocks XPC access to CoreDevice. "
        "For Codex CLI: add `sandbox_mode = \"danger-full-access\"` near the top of ~/.codex/config.toml and restart the session. "
        "Otherwise, check: (1) Simulator booted? open Simulator.app. "
        "(2) iPhone unlocked, plugged via USB, Trust This Computer accepted? "
        "(3) Developer Mode on (Settings > Privacy & Security > Developer Mode)? "
        "(4) Just plugged in? CoreDevice tunnel takes 5-15s — re-run, optionally with --wait 15."
    )
pretty = sys.argv[3]=="1"
print(json.dumps(out, indent=2 if pretty else None,
                 separators=None if pretty else (",",":")))
' "$sim_json" "$phys_json" "${PRETTY_DEVICES:-1}"
}

cmd_devices() {
    # devices is naturally tiny — keep it pretty unless --compact.
    # --wait <seconds>: poll until at least one device shows up. Useful right
    # after an iPhone USB replug, where the CoreDevice tunnel takes 5-15s to
    # come back. Default 0 = single shot.
    local pretty=1 wait_secs=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --compact) pretty=0; shift ;;
            --pretty)  pretty=1; shift ;;
            --wait)    wait_secs="$(echo "$2" | sed 's/s$//')"; shift 2 ;;
            --wait=*)  wait_secs="$(echo "${1#--wait=}" | sed 's/s$//')"; shift ;;
            *) shift ;;
        esac
    done

    if [[ "${wait_secs:-0}" -le 0 ]]; then
        PRETTY_DEVICES="$pretty" device_list_json
        return 0
    fi

    local started_at; started_at=$(date +%s)
    local deadline=$((started_at + wait_secs))
    local out
    while :; do
        out=$(PRETTY_DEVICES=0 device_list_json)
        # Found at least one device? Re-render with the requested formatting.
        if echo "$out" | hh_python -c '
import json, sys
d = json.load(sys.stdin)
sys.exit(0 if (d["simulators"] or d["physical"]) else 1)
' 2>/dev/null; then
            PRETTY_DEVICES="$pretty" device_list_json
            return 0
        fi
        if [[ $(date +%s) -ge $deadline ]]; then
            # Final shot for the canonical empty-with-hint output.
            PRETTY_DEVICES="$pretty" device_list_json
            return 0
        fi
        sleep 1
    done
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
    list=$(device_list_json)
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
