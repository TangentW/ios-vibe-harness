#!/usr/bin/env bash
# UI requests share one Python process for parsing, polling and matching.
set -u
set -o pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
cmd="${1:-}"; shift || true
hh_pop_udid "$@"
hh_ensure_target
set -- ${REPLY_ARGS[@]+"${REPLY_ARGS[@]}"}
base=$(hh_wda_base_url) || hh_die wda_unreachable "Cannot resolve the device tunnel" "Run setup."
[[ "$cmd" == describe ]] && set -- --limit 80 "$@"
result=$(hh_python "$HARNESS_PY/ui.py" "$base" "$(hh_session_id_file)" "$cmd" "$@") || { printf '%s\n' "$result"; exit 1; }
printf '%s\n' "$result"
event="ui.$cmd"
case "$cmd" in tap-on|clear-text) event="action.$cmd" ;; esac
hh_session_record "$event" "$(printf '%s' "$result" | hh_python -c 'import json,sys;d=json.load(sys.stdin);print(json.dumps({k:v for k,v in d.items() if k in ("ok","action","x","y","matched","found","stable","elapsed_s")}))')"
