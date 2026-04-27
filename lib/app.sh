#!/usr/bin/env bash
# Subcommands: apps, launch, terminate, install, uninstall, openurl
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

cmd_apps() {
    # Default behavior: User apps only (System apps are usually noise for testing).
    # Use --system or --all to override. Output is compact, capped at --limit (200).
    local filter="user" limit=200 pretty=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --user)   filter="user"; shift ;;
            --system) filter="system"; shift ;;
            --all)    filter="all"; shift ;;
            --limit)  limit="$2"; shift 2 ;;
            --limit=*) limit="${1#--limit=}"; shift ;;
            --pretty) pretty=1; shift ;;
            *) shift ;;
        esac
    done
    hh_pop_udid "$@"
    hh_ensure_target

    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        local raw
        raw=$(xcrun simctl listapps "$HARNESS_UDID" 2>/dev/null) || \
            hh_die "simctl_failed" "Failed to list apps on simulator $HARNESS_UDID." "Is the simulator booted?"
        echo "$raw" | hh_python -c '
import json,re,sys
text=sys.stdin.read()
filt=sys.argv[1]
limit=int(sys.argv[2])
pretty=sys.argv[3]=="1"
out=[]
for m in re.finditer(r"\"([^\"\n]+?)\"\s*=\s*\{([^}]*?)\};", text, re.S):
    bid=m.group(1); body=m.group(2)
    nm=re.search(r"CFBundleDisplayName\s*=\s*(?:\"([^\"]+)\"|([^;\n]+));", body)
    tp=re.search(r"ApplicationType\s*=\s*(\w+);", body)
    name=(nm.group(1) if nm and nm.group(1) else (nm.group(2).strip() if nm and nm.group(2) else bid))
    typ="User" if (tp and tp.group(1)=="User") else "System"
    if filt=="user" and typ!="User": continue
    if filt=="system" and typ!="System": continue
    out.append({"bundleId":bid,"name":name,"type":typ})
out.sort(key=lambda x:(x["type"]!="User",x["name"].lower()))
total=len(out)
truncated=total>limit
if truncated: out=out[:limit]
res={"ok":True,"filter":filt,"apps":out}
if truncated: res["truncated"]=True; res["total"]=total
print(json.dumps(res, indent=2 if pretty else None,
                 separators=None if pretty else (",",":")))
' "$filter" "$limit" "$pretty"
        return 0
    fi

    # Physical device: use xcrun devicectl device info apps if available.
    local raw
    raw=$(hh_with_timeout 15 xcrun devicectl device info apps --device "$HARNESS_UDID" --json-output /dev/stdout 2>/dev/null || true)
    if [[ -n "$raw" ]]; then
        echo "$raw" | hh_python -c '
import json,sys
filt=sys.argv[1]
limit=int(sys.argv[2])
pretty=sys.argv[3]=="1"
raw=sys.stdin.read()
s=raw.find("{")
if s<0:
    print(json.dumps({"ok":False,"error_code":"app_list_failed","message":"empty devicectl output"}))
    sys.exit(1)
try:
    j=json.loads(raw[s:])
except Exception as e:
    print(json.dumps({"ok":False,"error_code":"app_list_failed","message":str(e)}))
    sys.exit(1)
apps=j.get("result",{}).get("installedApps",[]) or j.get("result",{}).get("apps",[])
out=[]
for a in apps:
    bid=a.get("bundleIdentifier") or a.get("bundleID")
    if not bid: continue
    typ="User" if a.get("appCategoryType","").lower()=="user" or a.get("installationType","")=="User" else "System"
    name=a.get("name") or a.get("displayName") or bid
    if filt=="user" and typ!="User": continue
    if filt=="system" and typ!="System": continue
    out.append({"bundleId":bid,"name":name,"type":typ})
out.sort(key=lambda x:(x["type"]!="User",x["name"].lower()))
total=len(out)
truncated=total>limit
if truncated: out=out[:limit]
res={"ok":True,"filter":filt,"apps":out}
if truncated: res["truncated"]=True; res["total"]=total
print(json.dumps(res, indent=2 if pretty else None,
                 separators=None if pretty else (",",":")))
' "$filter" "$limit" "$pretty"
        return 0
    fi
    hh_die "app_list_failed" "Cannot enumerate apps on $HARNESS_UDID." \
           "Update Xcode (devicectl required for physical devices). On Xcode <15, app listing on real devices is not supported."
}

cmd_launch() {
    [[ $# -ge 1 ]] || hh_die "usage" "Missing bundleId" "Usage: launch <bundleId>"
    local bid="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        if ! xcrun simctl launch "$HARNESS_UDID" "$bid" >/dev/null 2>&1; then
            hh_die "app_not_installed" "Failed to launch $bid on simulator. App may not be installed." \
                   "Verify with 'apps --user' or 'install <path>'."
        fi
    else
        # WDA activate (works for installed apps).
        local body; body=$(hh_python -c 'import json,sys;print(json.dumps({"bundleId":sys.argv[1]}))' "$bid")
        local base
        if ! base=$(hh_require_wda_base); then
            printf '%s
' "$base"
            exit 1
        fi
        local sid_file; sid_file=$(hh_session_id_file)
        if ! hh_python "$HARNESS_PY/wda_request.py" "$base" POST "/session/{session}/wda/apps/launch" \
            --body-json "$body" --session-file "$sid_file" --ensure-session --timeout 30 >/dev/null 2>&1; then
            # Fallback: activate
            hh_python "$HARNESS_PY/wda_request.py" "$base" POST "/session/{session}/wda/apps/activate" \
                --body-json "$body" --session-file "$sid_file" --ensure-session --timeout 30 >/dev/null \
                || hh_die "app_not_installed" "Failed to launch $bid on device." "Run 'apps --user' to confirm bundleId."
        fi
    fi
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"launch","bundleId":sys.argv[1]}))
' "$bid"
    hh_session_record "app.launch" "{\"bundleId\":\"$bid\"}"
}

cmd_terminate() {
    [[ $# -ge 1 ]] || hh_die "usage" "Missing bundleId" "Usage: terminate <bundleId>"
    local bid="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        xcrun simctl terminate "$HARNESS_UDID" "$bid" >/dev/null 2>&1 || true
    else
        local body; body=$(hh_python -c 'import json,sys;print(json.dumps({"bundleId":sys.argv[1]}))' "$bid")
        local base
        if ! base=$(hh_require_wda_base); then
            printf '%s
' "$base"
            exit 1
        fi
        local sid_file; sid_file=$(hh_session_id_file)
        hh_python "$HARNESS_PY/wda_request.py" "$base" POST "/session/{session}/wda/apps/terminate" \
            --body-json "$body" --session-file "$sid_file" --ensure-session --timeout 15 >/dev/null 2>&1 || true
    fi
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"terminate","bundleId":sys.argv[1]}))
' "$bid"
    hh_session_record "app.terminate" "{\"bundleId\":\"$bid\"}"
}

cmd_install() {
    [[ $# -ge 1 ]] || hh_die "usage" "Missing path" "Usage: install <path-to-.app-or-.ipa>"
    local pkg="$1"
    [[ -e "$pkg" ]] || hh_die "install_path_missing" "File not found: $pkg" "Check the path."
    hh_pop_udid "${@:2}"
    hh_ensure_target

    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        xcrun simctl install "$HARNESS_UDID" "$pkg" 2>&1 \
            || hh_die "install_failed" "simctl install failed." "Verify it's a .app bundle for the simulator's architecture."
    else
        if xcrun --find devicectl >/dev/null 2>&1; then
            xcrun devicectl device install app --device "$HARNESS_UDID" "$pkg" 2>&1 \
                || hh_die "install_failed" "devicectl install failed." "Verify .ipa is signed for this device's team or you have a free provisioning profile."
        else
            hh_die "install_unsupported" "Cannot install on physical device without devicectl." "Update Xcode to 15+."
        fi
    fi
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"install","path":sys.argv[1]}))
' "$pkg"
    hh_session_record "app.install" "{\"path\":\"$pkg\"}"
}

cmd_uninstall() {
    [[ $# -ge 1 ]] || hh_die "usage" "Missing bundleId" "Usage: uninstall <bundleId>"
    local bid="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target
    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        xcrun simctl uninstall "$HARNESS_UDID" "$bid" >/dev/null 2>&1 \
            || hh_die "uninstall_failed" "simctl uninstall failed." "Bundle id may not be installed."
    else
        if xcrun --find devicectl >/dev/null 2>&1; then
            xcrun devicectl device uninstall app --device "$HARNESS_UDID" "$bid" >/dev/null 2>&1 \
                || hh_die "uninstall_failed" "devicectl uninstall failed." "Bundle id may not be installed."
        else
            hh_die "install_unsupported" "Cannot uninstall on physical device without devicectl." "Update Xcode to 15+."
        fi
    fi
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"uninstall","bundleId":sys.argv[1]}))
' "$bid"
    hh_session_record "app.uninstall" "{\"bundleId\":\"$bid\"}"
}

cmd_openurl() {
    [[ $# -ge 1 ]] || hh_die "usage" "Missing url" "Usage: openurl \"<url>\""
    local url="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        xcrun simctl openurl "$HARNESS_UDID" "$url" >/dev/null 2>&1 \
            || hh_die "openurl_failed" "simctl openurl failed." "Make sure the URL is valid (e.g. https://... or myapp://...)."
    else
        # WDA url endpoint.
        local body; body=$(hh_python -c 'import json,sys;print(json.dumps({"url":sys.argv[1]}))' "$url")
        local base
        if ! base=$(hh_require_wda_base); then
            printf '%s
' "$base"
            exit 1
        fi
        local sid_file; sid_file=$(hh_session_id_file)
        hh_python "$HARNESS_PY/wda_request.py" "$base" POST "/session/{session}/url" \
            --body-json "$body" --session-file "$sid_file" --ensure-session --timeout 15 >/dev/null \
            || hh_die "openurl_failed" "WDA POST /url failed." "Verify the scheme is registered on this iPhone."
    fi
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"openurl","url":sys.argv[1]}))
' "$url"
    hh_session_record "app.openurl" "{\"url\":\"$url\"}"
}

case "${1:-}" in
    apps)      shift; cmd_apps "$@" ;;
    launch)    shift; cmd_launch "$@" ;;
    terminate) shift; cmd_terminate "$@" ;;
    install)   shift; cmd_install "$@" ;;
    uninstall) shift; cmd_uninstall "$@" ;;
    openurl)   shift; cmd_openurl "$@" ;;
    *)         hh_die "usage" "Unknown subcommand for app.sh: ${1:-}" "Use: apps | launch | terminate | install | uninstall | openurl" ;;
esac
