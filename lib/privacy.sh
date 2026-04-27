#!/usr/bin/env bash
# Subcommand: reset-privacy <bundleId> [--service all|location|camera|...]
# Revokes a privacy grant so the app re-prompts on next use.
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

cmd_reset() {
    local service="all"
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --service) service="$2"; shift 2 ;;
            --service=*) service="${1#--service=}"; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    [[ $# -ge 1 ]] || hh_die "usage" "Missing bundleId" "Usage: reset-privacy <bundleId> [--service all|location|camera|microphone|photos|contacts|calendar|reminders|motion|media-library|tracking|all]"
    local bid="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    if [[ "$HARNESS_KIND" == "simulator" ]]; then
        if ! xcrun simctl privacy "$HARNESS_UDID" reset "$service" "$bid" >/dev/null 2>&1; then
            hh_die "privacy_reset_failed" "simctl privacy reset failed for $service $bid." \
                   "Check 'xcrun simctl privacy $HARNESS_UDID reset' help; service must be one of all|location|camera|microphone|photos|contacts|calendar|reminders|motion|media-library|tracking|user-tracking|address-book|home|liverpool|... ."
        fi
        hh_python -c '
import json,sys
print(json.dumps({"ok":True,"action":"reset_privacy","bundleId":sys.argv[1],"service":sys.argv[2]}))
' "$bid" "$service"
        hh_session_record "privacy.reset" "{\"bundleId\":\"$bid\",\"service\":\"$service\"}"
        return 0
    fi

    # Physical device: not supported via CLI. Best we can do is uninstall & reinstall.
    hh_python -c '
import json,sys
print(json.dumps({
  "ok": False,
  "error_code": "privacy_reset_unsupported_device",
  "message": "Apple does not expose privacy reset on physical iPhones via CLI.",
  "fix": "Uninstall the app and reinstall, OR Settings → " + sys.argv[1] + " on the iPhone, toggle privacy settings off."
}, indent=2))
' "$bid"
    exit 1
}

case "${1:-}" in
    reset)         shift; cmd_reset "$@" ;;
    reset-privacy) shift; cmd_reset "$@" ;;
    *)             hh_die "usage" "Unknown privacy subcommand: ${1:-}" "Use: reset" ;;
esac
