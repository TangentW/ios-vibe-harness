#!/usr/bin/env bash
# Subcommand: doctor
# Verifies the host environment can run the harness. Always exit 0 — print a
# checklist as JSON. The caller decides if any 'pass=false' items are blockers.

set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

doctor_main() {
    hh_require_macos

    local checks_json="["
    local first=1

    add_check() {
        # add_check <id> <pass:true|false> <message> [<fix>]
        local id="$1" pass="$2" msg="$3" fix="${4:-}"
        local frag
        frag=$(hh_python -c '
import json,sys
print(json.dumps({"id":sys.argv[1],"pass":sys.argv[2]=="true","message":sys.argv[3],"fix":sys.argv[4] or None}))
' "$id" "$pass" "$msg" "$fix")
        if [[ $first -eq 1 ]]; then
            first=0
            checks_json+="$frag"
        else
            checks_json+=",$frag"
        fi
    }

    # 1. xcode-select path
    if xcrun -f xcodebuild >/dev/null 2>&1; then
        local xc_path
        xc_path=$(xcode-select -p 2>/dev/null || echo "")
        add_check "xcode_path" true "Xcode at $xc_path"
    else
        add_check "xcode_path" false "Xcode command-line tools not configured" \
            "Install full Xcode from the App Store, then: sudo xcode-select -s /Applications/Xcode.app"
    fi

    # 2. Xcode license
    if /usr/bin/xcrun clang --version >/dev/null 2>&1; then
        add_check "xcode_license" true "Xcode license accepted"
    else
        add_check "xcode_license" false "Xcode license not accepted" \
            "sudo xcodebuild -license accept"
    fi

    # 3. simctl
    if command -v xcrun >/dev/null 2>&1 && xcrun simctl help >/dev/null 2>&1; then
        add_check "simctl" true "xcrun simctl available"
    else
        add_check "simctl" false "xcrun simctl not available" \
            "Install full Xcode (not just CLI tools) from the App Store."
    fi

    # 4. devicectl (Xcode 15+) — only check binary existence; do NOT enumerate devices here
    # because devicectl can hang for ~30s waiting for tunnel resolution when no device is plugged.
    if xcrun --find devicectl >/dev/null 2>&1; then
        add_check "devicectl" true "xcrun devicectl available"
    else
        add_check "devicectl" false "xcrun devicectl not available — physical-device support degraded" \
            "Update Xcode to 15.0+ from the App Store."
    fi

    # 5. python3
    if command -v python3 >/dev/null 2>&1 || command -v /usr/bin/python3 >/dev/null 2>&1; then
        add_check "python3" true "python3 available"
    else
        add_check "python3" false "python3 not found" \
            "xcode-select --install"
    fi

    # 6. curl
    if command -v curl >/dev/null 2>&1; then
        add_check "curl" true "curl available"
    else
        add_check "curl" false "curl not found" \
            "Install via Homebrew: brew install curl"
    fi

    # Optional dependency for physical recording only.
    if command -v ffmpeg >/dev/null 2>&1; then
        add_check "ffmpeg" true "FFmpeg available for physical-device recording"
    else
        add_check "ffmpeg" false "FFmpeg missing (only required for physical-device recording)" "brew install ffmpeg"
    fi

    # 7. xcodebuild reachable
    if command -v xcodebuild >/dev/null 2>&1; then
        local v
        v=$(xcodebuild -version 2>/dev/null | head -1)
        add_check "xcodebuild" true "${v:-xcodebuild OK}"
    else
        add_check "xcodebuild" false "xcodebuild not on PATH" \
            "Install Xcode from the App Store."
    fi

    # 8. Apple Developer team configured (only a hint — needed for real device WDA build).
    # Match `teamID` lines specifically; the plist has lots of unrelated 10-char IDs.
    local team_id=""
    for key in IDEProvisioningTeams IDEProvisioningTeamByIdentifier; do
        local raw
        raw=$(defaults read com.apple.dt.Xcode "$key" 2>/dev/null || true)
        if [[ -n "$raw" ]]; then
            team_id=$(printf '%s' "$raw" | grep -E 'teamID' | head -1 \
                | grep -oE '[A-Z0-9]{10}' | head -1 || true)
            [[ -n "$team_id" ]] && break
        fi
    done
    if [[ -n "$team_id" ]]; then
        add_check "team_id" true "Development team detected: $team_id"
    else
        add_check "team_id" false "No Xcode development team detected (only required for physical-device WDA)" \
            "Open Xcode → Settings → Accounts → sign in with your Apple ID. A free Apple ID works for personal devices."
    fi

    # 9. Disk free under HARNESS_HOME
    local free
    free=$(df -h "$HARNESS_HOME" 2>/dev/null | awk 'NR==2 {print $4}' || true)
    add_check "disk_free" true "Free disk space under $HARNESS_HOME: ${free:-unknown}"

    # Booted simulators / connected devices snapshot
    local sim_count="0"
    sim_count=$(xcrun simctl list devices booted 2>/dev/null | grep -c "Booted" || true)
    add_check "booted_simulators" true "Booted simulators: $sim_count"

    local dev_count="0"
    # devicectl list can take 30s+ when nothing is connected; bound it with a deadline.
    if xcrun --find devicectl >/dev/null 2>&1; then
        local devjson
        devjson=$(hh_with_timeout 8 xcrun devicectl list devices --json-output /dev/stdout 2>/dev/null || true)
        dev_count=$(printf '%s' "$devjson" | hh_python -c '
import json,sys
try:
    raw=sys.stdin.read()
    s=raw.find("{")
    if s<0:
        print(0); sys.exit(0)
    j=json.loads(raw[s:])
    devs=j.get("result",{}).get("devices",[])
    print(sum(1 for d in devs if d.get("connectionProperties",{}).get("transportType")=="wired" or d.get("connectionProperties",{}).get("transportType")=="localNetwork"))
except Exception:
    print(0)
' 2>/dev/null || echo 0)
    fi
    add_check "connected_devices" true "Connected physical devices: $dev_count"

    checks_json+="]"

    # Summary "ok" — true if no false on the "must" items.
    local ok_summary
    ok_summary=$(hh_python -c '
import json,sys
checks=json.loads(sys.argv[1])
must=("xcode_path","xcode_license","simctl","python3","curl","xcodebuild")
ok=all(c["pass"] for c in checks if c["id"] in must)
print("true" if ok else "false")
' "$checks_json")

    hh_python -c '
import json,sys
print(json.dumps({"ok":sys.argv[1]=="true","checks":json.loads(sys.argv[2]),"home":sys.argv[3]},indent=2))
' "$ok_summary" "$checks_json" "$HARNESS_HOME"
}

doctor_main "$@"
