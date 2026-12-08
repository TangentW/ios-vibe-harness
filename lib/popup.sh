#!/usr/bin/env bash
# Subcommand: dismiss [--auto|--allow|--deny]
# Detect a known iOS popup from data/popup_rules.json and tap the appropriate
# button. Safe no-op when no popup is detected.

set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

cmd_dismiss() {
    local policy="auto"
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto)  policy="auto"; shift ;;
            --allow) policy="allow"; shift ;;
            --deny)  policy="deny"; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    hh_pop_udid "$@"
    hh_ensure_target

    # Snapshot the current screen.
    local raw
    raw=$("$HARNESS_LIB/ui.sh" describe --nested --alerts-only --limit 0 --udid "$HARNESS_UDID") || { printf '%s\n' "$raw"; return 1; }
    [[ -n "$raw" ]] || { hh_python -c 'print("{\"ok\":true,\"found\":false}")'; return 0; }

    # Convert into the elements list shape that popup_match.py expects.
    local elements_json
    elements_json=$(echo "$raw" | hh_python -c '
import json,sys
d=json.load(sys.stdin)
print(json.dumps({"elements": d.get("elements",[])}))
')

    local match
    match=$(echo "$elements_json" | hh_python "$HARNESS_PY/popup_match.py" \
        --rules "$HARNESS_DATA/popup_rules.json" --policy "$policy") || { printf '%s\n' "$match"; return 1; }
    local found
    found=$(echo "$match" | hh_python -c 'import json,sys;print(json.load(sys.stdin).get("found",False))' 2>/dev/null || echo "False")

    if [[ "$found" != "True" ]]; then
        hh_python -c '
import json,sys
print(json.dumps({"ok":True,"found":False,"policy":sys.argv[1]}))
' "$policy"
        return 0
    fi

    local x y label cat decision
    x=$(echo "$match" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["tap_x"])')
    y=$(echo "$match" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["tap_y"])')
    label=$(echo "$match" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["label"])')
    cat=$(echo "$match" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["category"])')
    decision=$(echo "$match" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["decision"])')

    local tapped
    tapped=$("$HARNESS_LIB/action.sh" tap "$x" "$y" --udid "$HARNESS_UDID" --no-popup-check) || { printf '%s\n' "$tapped"; return 1; }

    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"found":True,"category":sys.argv[1],"policy":sys.argv[2],"decision":sys.argv[3],"label":sys.argv[4],"tap":{"x":int(sys.argv[5]),"y":int(sys.argv[6])}},indent=2))
' "$cat" "$policy" "$decision" "$label" "$x" "$y"
    hh_session_record "popup.dismiss" "$(hh_python -c '
import json,sys
print(json.dumps({"category":sys.argv[1],"decision":sys.argv[2],"label":sys.argv[3]}))
' "$cat" "$decision" "$label")"
}

case "${1:-}" in
    dismiss) shift; cmd_dismiss "$@" ;;
    *)       hh_die "usage" "Unknown popup subcommand: ${1:-}" "Use: dismiss [--auto|--allow|--deny]" ;;
esac
