#!/usr/bin/env bash
# Subcommands: setup (build & install/launch WDA), end (release session), _tunnel_ip (internal)
# WDA management for both physical devices and simulators. Simulator does not
# require a code-signed install — we run xcodebuild test against the simulator
# destination so WDA listens on localhost:8100. Physical device uses the
# CoreDevice tunnel IP discovered via 'xcrun devicectl'.

set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

WDA_REPO="${IOS_HARNESS_WDA_REPO:-https://github.com/appium/WebDriverAgent.git}"
WDA_REF="${IOS_HARNESS_WDA_REF:-v16.15.3}"

wda_ensure_source() {
    local key dest
    key=$(hh_python -c 'import hashlib,sys;print(hashlib.sha256((sys.argv[1]+"\n"+sys.argv[2]).encode()).hexdigest()[:16])' "$WDA_REPO" "$WDA_REF")
    dest="$HARNESS_WDA_BUILD_DIR/sources/$key"
    if [[ ! -d "$dest/WebDriverAgent.xcodeproj" ]]; then
        mkdir -p "$dest"
        git -C "$dest" init -q >&2 &&
        git -C "$dest" fetch --depth 1 "$WDA_REPO" "$WDA_REF" >&2 &&
        git -C "$dest" checkout -q --detach FETCH_HEAD >&2 || return 1
    fi
    echo "$dest"
}

wda_detect_team_id() {
    # Look for `teamID = "ABCDE12345";` lines specifically — the plist has lots
    # of 10-char IDs (UUIDs, hashes) we don't want to confuse for the team id.
    local team_id=""
    for key in IDEProvisioningTeams IDEProvisioningTeamByIdentifier; do
        local raw
        raw=$(defaults read com.apple.dt.Xcode "$key" 2>/dev/null || true)
        if [[ -n "$raw" ]]; then
            team_id=$(printf '%s' "$raw" \
                | grep -E 'teamID' \
                | head -1 \
                | grep -oE '[A-Z0-9]{10}' \
                | head -1 || true)
            [[ -n "$team_id" ]] && break
        fi
    done
    echo "$team_id"
}

wda_pre_trigger_codesign_dialog() {
    # Pre-warm the macOS keychain dialog so the user clicks "Always Allow"
    # *before* the long xcodebuild starts. If the dialog is missed mid-build,
    # xcodebuild exits 70.
    local team_id="$1"
    [[ -n "$team_id" ]] || return 0
    local identity
    identity=$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -E 'Apple (Development|Developer)' \
        | grep "$team_id" \
        | head -1 \
        | sed -E 's/.*"([^"]+)".*/\1/' || true)
    [[ -n "$identity" ]] || return 0
    local tmpbin="/tmp/ios_harness_codesign_${RANDOM}"
    cp /bin/ls "$tmpbin"
    hh_info "Pre-triggering codesign dialog with identity: $identity"
    hh_info "WATCH YOUR MAC SCREEN — if a keychain dialog appears, click 'Always Allow'."
    codesign -f -s "$identity" "$tmpbin" >/dev/null 2>&1 || true
    rm -f "$tmpbin"
}

wda_tunnel_ip() {
    # Echo the tunnel IP for a given UDID, or empty.
    local udid="$1"
    xcrun --find devicectl >/dev/null 2>&1 || return 1
    hh_with_timeout 10 xcrun devicectl device info details --device "$udid" --quiet --json-output /dev/stdout 2>/dev/null \
        | hh_python -c '
import json,sys
raw=sys.stdin.read()
try:
    d=json.loads(raw[raw.index("{"):])["result"]
    cp={**d.get("connectionProperties",{}), **d.get("properties",{}).get("connection",{})}
    print(cp.get("tunnelIPAddress") or "")
except (ValueError,KeyError):
    sys.exit(1)
'

}

wda_is_running() {
    # wda_is_running <base_url>
    local base="$1"
    local out
    out=$(curl --noproxy '*' -sS --max-time 3 "${base}/status" 2>/dev/null || true)
    [[ -z "$out" ]] && return 1
    echo "$out" | hh_python -c '
import json,re,sys
try:
    d=json.load(sys.stdin)
    value=d.get("value",{})
    version=value.get("build",{}).get("version")
    expected=sys.argv[1].removeprefix("v")
    version_ok=not version or not re.fullmatch(r"\d+\.\d+\.\d+(?:[-+].*)?", expected) or version==expected
    sys.exit(0 if value.get("ready") and version_ok else 1)
except Exception:
    sys.exit(1)
' "$WDA_REF"
}

wda_wait_until_ready() {
    # wda_wait_until_ready <base_url> <max_sec>
    local base="$1" maxs="${2:-60}"
    local deadline=$((SECONDS + maxs))
    while [[ $SECONDS -lt $deadline ]]; do
        if wda_is_running "$base"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

wda_log_path() {
    echo "$HARNESS_LOG_DIR/wda-${1}.log"
}

wda_pid_file() {
    echo "$HARNESS_RUNTIME_DIR/wda-${1}.pid"
}

# Liveness check used by other lib modules (action / app / screen / ui).
# Returns 0 if WDA HTTP /status is healthy on the current target, 1 otherwise.
# Intentionally fast: a single 2 s curl. Callers can act on a non-zero exit
# by emitting a clean wda_unreachable error instead of letting downstream
# requests time out and produce misleading errors like screenshot_failed.
hh_wda_probe_or_die() {
    local base
    if ! base=$(hh_wda_base_url); then
        if [[ "$HARNESS_KIND" == "physical" ]]; then
            hh_die "wda_unreachable" "Could not resolve CoreDevice tunnel IP for $HARNESS_UDID." \
                   "Re-plug USB, unlock the iPhone, and run 'ios-harness setup' again."
        else
            hh_die "wda_unreachable" "Cannot determine WDA base URL." "Run 'ios-harness setup'."
        fi
    fi
    if ! curl --noproxy '*' -sS --max-time 2 "${base}/status" 2>/dev/null \
            | hh_python -c 'import json,sys
try:
    d=json.load(sys.stdin)
    sys.exit(0 if d.get("value",{}).get("ready") else 1)
except Exception:
    sys.exit(1)' 2>/dev/null; then
        # Stale state — wipe it so the next setup is clean, then surface a
        # specific error code instead of a confusing downstream one.
        hh_state_unset "wda_ready_${HARNESS_UDID}"
        rm -f "$(hh_session_id_file)" 2>/dev/null || true
        hh_die "wda_unreachable" \
               "WDA is not responding on ${base}. The runner may have been killed (e.g. by an agent sandbox cleaning up background processes between tool calls)." \
               "Run 'ios-harness setup' to relaunch WDA. This is normally a 5 s no-op once the build is cached."
    fi
}

wda_launch_xcodebuild_test() {
    # wda_launch_xcodebuild_test <udid> <destination>
    # destination examples: 'platform=iOS Simulator,id=<udid>'  OR  'id=<udid>'
    local udid="$1" destination="$2"
    local proj derived team_id
    proj=$(wda_ensure_source) || hh_die wda_clone_failed "Cannot fetch WDA $WDA_REF" "Check the repository/ref and network. As used by setup, source caches are separate from older checkouts."
    local platform=iphoneos
    [[ "$destination" == platform=iOS\ Simulator,* ]] && platform=iphonesimulator
    derived="$HARNESS_WDA_BUILD_DIR/derived-$platform"
    team_id=$(wda_detect_team_id)

    local args=(
        test-without-building
        -project "$proj/WebDriverAgent.xcodeproj"
        -scheme WebDriverAgentRunner
        -destination "$destination"
        -derivedDataPath "$derived"
    )

    local wda_bundle_id="${IOS_HARNESS_WDA_BUNDLE_ID:-${IOS_HARNESS_WDA_BUNDLE_PREFIX:-com.iosharness}.${team_id:-local}.WebDriverAgentRunner}"
    local fingerprint stamp="$derived/harness-build.json"
    fingerprint=$(hh_python -c 'import json,sys;print(json.dumps(sys.argv[1:]))' "$(git -C "$proj" rev-parse HEAD)" "$(xcodebuild -version)" "$team_id" "$wda_bundle_id" "$platform")
    local need_build=0
    if [[ "${HH_FORCE_BUILD:-0}" -eq 1 ]] || [[ ! -d "$derived/Build/Products/Debug-$platform/WebDriverAgentRunner-Runner.app" ]] || [[ ! -f "$stamp" ]] || [[ "$(cat "$stamp" 2>/dev/null)" != "$fingerprint" ]]; then
        need_build=1
    fi

    if [[ "$need_build" -eq 1 ]]; then
        hh_info "First-time WDA build (this can take 3-5 min)..."
        if [[ -z "$team_id" ]] && [[ "$destination" == id=* ]]; then
            hh_die "team_id_missing" "Cannot build WDA for a physical device without a development team." \
                   "Open Xcode → Settings → Accounts → sign in with your Apple ID."
        fi
        wda_pre_trigger_codesign_dialog "$team_id"

        hh_info "WDA bundle id: $wda_bundle_id (override with IOS_HARNESS_WDA_BUNDLE_ID)"

        local build_args=(
            build-for-testing
            -project "$proj/WebDriverAgent.xcodeproj"
            -scheme WebDriverAgentRunner
            -destination "$destination"
            -derivedDataPath "$derived"
            -allowProvisioningUpdates
            -allowProvisioningDeviceRegistration
            "PRODUCT_BUNDLE_IDENTIFIER=$wda_bundle_id"
            "CODE_SIGN_STYLE=Automatic"
        )
        if [[ -n "$team_id" ]]; then
            build_args+=("DEVELOPMENT_TEAM=$team_id")
        fi
        local build_log="$HARNESS_LOG_DIR/wda-build-${udid}.log"
        local code=0
        xcodebuild "${build_args[@]}" >"$build_log" 2>&1 || code=$?
        if [[ "$code" -ne 0 ]]; then
            if grep -q "Developer Mode" "$build_log"; then
                hh_die "developer_mode_off" "Developer Mode is not enabled on the iPhone." \
                       "On the iPhone: Settings → Privacy & Security → Developer Mode → On → restart phone."
            fi
            if grep -q "trust this computer\|Trust This Computer" "$build_log"; then
                hh_die "device_not_trusted" "iPhone has not trusted this Mac." \
                       "Unlock the iPhone and tap 'Trust' on the popup. If the popup is gone, unplug then re-plug USB."
            fi
            if grep -q "Bundle Identifier .* is not available\|is unavailable" "$build_log"; then
                hh_die "wda_bundle_unavailable" "WDA bundle id '$wda_bundle_id' is already registered to another team." \
                       "Set IOS_HARNESS_WDA_BUNDLE_PREFIX to something unique to you (e.g. dev.<your-name>) and re-run setup --force."
            fi
            if grep -q "No signing certificate\|No profiles\|provisioning" "$build_log"; then
                hh_die "wda_provisioning" "Provisioning / signing failed." \
                       "Open Xcode → Settings → Accounts → make sure your Apple ID is signed in. For a personal Apple ID free account, expect a 7-day re-sign cadence."
            fi
            if [[ $code -eq 70 ]] || grep -q "code object is not signed" "$build_log"; then
                hh_die "wda_codesign_dialog" "macOS keychain blocked codesign access." \
                       "Re-run setup; when the keychain dialog appears asking codesign to access your signing certificate, click 'Always Allow'. Tail $build_log for details."
            fi
            hh_die "wda_build_failed" "xcodebuild build-for-testing failed (exit $code)." \
                   "Inspect the build log: $build_log"
        fi
        printf '%s\n' "$fingerprint" > "$stamp"
        hh_info "WDA build succeeded (bundle: $wda_bundle_id)."
    fi

    local logf pidf
    logf=$(wda_log_path "$udid")
    pidf=$(wda_pid_file "$udid")

    # A live xcodebuild process alone does not imply a usable WDA server.
    if [[ -f "$pidf" ]]; then
        hh_python "$HARNESS_PY/background.py" stop "$pidf" TERM || hh_die wda_stop_failed "Previous runner did not stop"
        rm -f "$pidf"
    fi
    : > "$logf"
    hh_info "Launching WDA (output → $logf)"
    hh_python "$HARNESS_PY/background.py" start "$pidf" "$logf" env "TEST_RUNNER_USE_PORT=$HARNESS_WDA_PORT" "TEST_RUNNER_MJPEG_SERVER_PORT=$HARNESS_MJPEG_PORT" xcodebuild "${args[@]}" || hh_die wda_launch_failed "Cannot start WDA runner"
    local pid; pid=$(cat "$pidf" 2>/dev/null)
    hh_info "WDA xcodebuild pid=${pid:-<not yet recorded>}"

    # Wait for "ServerURLHere" marker (max 90s) to know the WDA server is up.
    local i=0
    while [[ $i -lt 90 ]]; do
        if grep -q "ServerURLHere->" "$logf" 2>/dev/null; then
            hh_info "WDA reported ServerURLHere after ${i}s"
            return 0
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
            if grep -q "Could not launch.*because the .* could not be verified\|application could not be verified\|Untrusted Developer\|Developer App Certificate is not trusted\|profile has not been explicitly trusted" "$logf" 2>/dev/null; then
                hh_die "wda_runner_untrusted" \
                       "iPhone refused the WDA app: 'Untrusted Developer'." \
                       "Settings → General → VPN & Device Management → trust your developer profile, then re-run 'ios-harness setup'."
            fi
            if grep -q "device is locked\|Phone is passcode protected" "$logf" 2>/dev/null; then
                hh_die "device_locked" "iPhone was locked during WDA launch." \
                       "Unlock the iPhone (keep it unlocked the whole time), then re-run 'ios-harness setup'."
            fi
            if grep -q "DTXConnection.*refused channel\|test runner exited with code 74\|Early unexpected exit" "$logf"; then
                hh_die wda_test_runner_failed "XCTest runner exited before WDA became ready. See $logf" "Check device trust, Developer Mode and Enable UI Automation; inspect the log for the actual launch error."
            fi
            hh_die "wda_process_died" "WDA xcodebuild exited unexpectedly. See $logf" \
                   "Inspect the log; common causes: device locked, unplugged, sleep, or untrusted developer profile."
        fi
        sleep 1
        i=$((i+1))
    done
    # No marker but process is alive — caller will retry HTTP.
    hh_warn "Did not see ServerURLHere within 90s; WDA may still come up."
    return 0
}

cmd_setup() {
    local force=0 started=$SECONDS reason=unreachable
    export HH_FORCE_BUILD=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force) force=1; shift ;;
            *) shift ;;
        esac
    done

    hh_pop_udid "$@"
    hh_ensure_target
    export HH_FORCE_BUILD="$force"
    if [[ "$HARNESS_KIND" == physical ]]; then
        local tunnel
        tunnel=$(wda_tunnel_ip "$HARNESS_UDID")
        [[ -n "$tunnel" ]] || hh_die wda_unreachable "No CoreDevice tunnel for $HARNESS_UDID" "Connect and unlock the iPhone."
        hh_state_set "tunnel_${HARNESS_UDID}" "$tunnel"
    fi
    [[ "$force" -eq 1 ]] && reason=forced

    if [[ "$force" -eq 1 ]]; then
        # Rebuild with the current signing/source configuration.
        hh_state_unset "screen_${HARNESS_UDID}"
        rm -f "$(hh_session_id_file "$HARNESS_UDID")" 2>/dev/null || true
        local pidf; pidf=$(wda_pid_file "$HARNESS_UDID")
        if [[ -f "$pidf" ]]; then
            hh_python "$HARNESS_PY/background.py" stop "$pidf" TERM || hh_die wda_stop_failed "Previous runner did not stop"
            rm -f "$pidf"
        fi
    fi

    local config previous_config
    config=$(hh_python -c 'import json,sys;print(json.dumps(sys.argv[1:]))' "$WDA_REPO" "$WDA_REF" "$(xcodebuild -version)" "$(wda_detect_team_id)" "${IOS_HARNESS_WDA_BUNDLE_ID:-}" "${IOS_HARNESS_WDA_BUNDLE_PREFIX:-com.iosharness}" "$HARNESS_WDA_PORT" "$HARNESS_MJPEG_PORT")
    previous_config=$(hh_state_get "wda_config_${HARNESS_UDID}")
    if [[ -n "$previous_config" && "$previous_config" != "$config" ]]; then
        force=1; reason=config_changed
    fi
    local base
    # Skip the probe baked into hh_require_wda_base — we are *the* thing that
    # makes WDA reachable; calling it pre-launch would always trip the
    # liveness check and short-circuit our work.
    HH_SKIP_WDA_PROBE=1 base=$(hh_wda_base_url 2>/dev/null || true)

    if [[ "$force" -eq 0 ]] && [[ -n "$base" ]] && wda_is_running "$base" 2>/dev/null; then
        # Already up — fast path.
        local sid_file
        sid_file=$(hh_session_id_file)
        local response
        response=$(hh_python "$HARNESS_PY/wda_request.py" "$base" GET "/session/{session}/window/size" \
            --session-file "$sid_file" --ensure-session --timeout 10) || { printf '%s\n' "$response"; return 1; }
        hh_state_set "wda_ready_${HARNESS_UDID}" "1"
        hh_state_set "wda_config_${HARNESS_UDID}" "$config"
        hh_python -c '
import json,sys
print(json.dumps({"ok":True,"status":"already_running","udid":sys.argv[1],"kind":sys.argv[2],"base_url":sys.argv[3]},indent=2))
' "$HARNESS_UDID" "$HARNESS_KIND" "$base"
        hh_session_record "wda.setup" "{\"udid\":\"$HARNESS_UDID\",\"status\":\"already_running\",\"elapsed_s\":$((SECONDS-started)),\"reason\":\"reuse\"}"
        return 0
    fi

    local destination
    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        destination="platform=iOS Simulator,id=$HARNESS_UDID"
    else
        # Need tunnel IP for physical device.
        local tip
        tip=$(hh_state_get "tunnel_${HARNESS_UDID}")
        if [[ -z "$tip" ]]; then
            hh_die "wda_unreachable" "No CoreDevice tunnel IP for $HARNESS_UDID." \
                   "Connect the iPhone via USB, unlock it, tap Trust, then re-run. Update Xcode if devicectl is missing."
        fi
        hh_state_set "tunnel_${HARNESS_UDID}" "$tip"
        destination="id=$HARNESS_UDID"

        # Pre-flight reminder for the physical-device path. Apple intentionally
        # gates UI automation behind a Settings toggle that even Developer Mode
        # does not auto-enable; you cannot detect it from the Mac side.
        hh_info "Physical device pre-flight — verify before continuing:"
        hh_info "  [iPhone] Settings -> Privacy & Security -> Developer Mode -> ON (already verified by 'devices')"
        hh_info "  [iPhone] Settings -> Developer -> Enable UI Automation -> ON  *** EASY TO MISS ***"
        hh_info "  [iPhone] Stay unlocked for the entire setup process."
        hh_info "  [Mac]    Watch for a keychain dialog asking codesign for access -> click 'Always Allow'."
    fi

    wda_launch_xcodebuild_test "$HARNESS_UDID" "$destination"

    # Now wait for WDA HTTP to respond.
    HH_SKIP_WDA_PROBE=1 base=$(hh_require_wda_base) || exit 1
    if ! wda_wait_until_ready "$base" 90; then
        hh_die "wda_unreachable" "WebDriverAgent did not respond on $base after 90s." \
               "Keep the iPhone unlocked. Inspect $(wda_log_path "$HARNESS_UDID"). If the build needs to redo signing, run setup --force."
    fi

    # Pre-create a session so subsequent commands don't pay that latency.
    local sid_file
    sid_file=$(hh_session_id_file)
    rm -f "$sid_file"
    hh_python "$HARNESS_PY/wda_request.py" "$base" GET "/session/{session}/window/size" \
        --session-file "$sid_file" --ensure-session --timeout 15 >/dev/null || hh_die wda_session_create_failed "WDA is up but session creation failed"

    hh_state_set "wda_ready_${HARNESS_UDID}" "1"
    hh_state_set "wda_config_${HARNESS_UDID}" "$config"

    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"status":"ready","udid":sys.argv[1],"kind":sys.argv[2],"base_url":sys.argv[3],"log":sys.argv[4]},indent=2))
' "$HARNESS_UDID" "$HARNESS_KIND" "$base" "$(wda_log_path "$HARNESS_UDID")"
    hh_session_record "wda.setup" "{\"udid\":\"$HARNESS_UDID\",\"status\":\"ready\",\"elapsed_s\":$((SECONDS-started)),\"reason\":\"$reason\"}"
}

cmd_end() {
    hh_pop_udid "$@"
    local udid="$REPLY_UDID"
    if [[ -z "$udid" ]]; then
        udid=$(hh_state_get "current_udid")
    fi
    [[ -n "$udid" ]] || hh_die "no_target" "No target to end." "Run 'use <udid>' first or pass --udid."

    if [[ -f "$HARNESS_RUNTIME_DIR/record-$udid.pid" ]]; then
        "$HARNESS_LIB/screen.sh" record stop --udid "$udid" >/dev/null || hh_die record_stop_failed "Recording did not finish; inspect the recording log before retrying end"
    fi
    local pidf; pidf=$(wda_pid_file "$udid")
    if [[ -f "$pidf" ]]; then
        hh_python "$HARNESS_PY/background.py" stop "$pidf" TERM || hh_die wda_stop_failed "Runner did not stop"
        rm -f "$pidf"
    fi
    rm -f "$(hh_session_id_file "$udid")" 2>/dev/null || true
    hh_state_unset "wda_ready_${udid}"
    hh_state_unset "screen_${udid}"

    # Kill any background log followers
    local log_pid_glob="$HARNESS_RUNTIME_DIR/log-*-${udid}.pid"
    for f in $log_pid_glob; do
        [[ -e "$f" ]] || continue
        hh_python "$HARNESS_PY/background.py" stop "$f" TERM || hh_die log_stop_failed "Log follower did not stop"
        rm -f "$f" "${f%.pid}.path"
    done

    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"udid":sys.argv[1],"status":"released"},indent=2))
' "$udid"
}

case "${1:-}" in
    setup)       shift; cmd_setup "$@" ;;
    end)         shift; cmd_end "$@" ;;
    _tunnel_ip)  shift; wda_tunnel_ip "$@" ;;
    _is_running) shift; wda_is_running "$@" ;;
    *)           hh_die "usage" "Unknown subcommand for wda.sh: ${1:-}" "Use: setup | end" ;;
esac
