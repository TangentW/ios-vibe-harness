#!/usr/bin/env bash
# Subcommands: scan, describe, screen-size, wait-for, wait-for-stable
set -u
set -o pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

# Thin alias kept for ui.sh callers — real implementation is hh_get_screen_size in common.sh.
ui_get_screen_size() { hh_get_screen_size; }

ui_get_source_xml() {
    # Prints the raw source string that WDA returns (XML payload).
    local base
    if ! base=$(hh_require_wda_base); then
        printf '%s\n' "$base"
        exit 1
    fi
    local sid_file; sid_file=$(hh_session_id_file)
    hh_python "$HARNESS_PY/wda_request.py" "$base" GET "/session/{session}/source" \
        --session-file "$sid_file" --ensure-session --timeout 20
}

cmd_screen_size() {
    hh_pop_udid "$@"
    hh_ensure_target
    local sz; sz=$(ui_get_screen_size)
    local w h; w=${sz% *}; h=${sz#* }
    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"width":int(sys.argv[1]),"height":int(sys.argv[2])}))
' "$w" "$h"
}

cmd_scan() {
    local region="full" query="" max_elements="30" pretty=0 verbose=0 include_unlabeled=0
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --region) region="$2"; shift 2 ;;
            --region=*) region="${1#--region=}"; shift ;;
            --query)  query="$2"; shift 2 ;;
            --query=*) query="${1#--query=}"; shift ;;
            --max|--limit) max_elements="$2"; shift 2 ;;
            --max=*) max_elements="${1#--max=}"; shift ;;
            --limit=*) max_elements="${1#--limit=}"; shift ;;
            --pretty) pretty=1; shift ;;
            --verbose) verbose=1; shift ;;
            --include-unlabeled) include_unlabeled=1; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    hh_pop_udid "$@"
    hh_ensure_target

    local raw; raw=$(ui_get_source_xml) || true
    [[ -n "$raw" ]] || hh_die "wda_unreachable" "WDA returned no source." "Run 'setup' (and unlock the iPhone)."

    local sz; sz=$(ui_get_screen_size)
    local w h; w=${sz% *}; h=${sz#* }

    local extra_flags=()
    [[ "$pretty" -eq 1 ]] && extra_flags+=(--pretty)
    [[ "$verbose" -eq 1 ]] && extra_flags+=(--verbose)
    [[ "$include_unlabeled" -eq 1 ]] && extra_flags+=(--include-unlabeled)

    local out
    out=$(echo "$raw" | hh_python "$HARNESS_PY/parse_source.py" \
        --region "$region" --query "$query" \
        --screen-w "$w" --screen-h "$h" \
        --max "$max_elements" \
        --interactive-only ${extra_flags[@]+"${extra_flags[@]}"})

    # Wrap with caller metadata, preserving the compact/pretty choice.
    echo "$out" | hh_python -c '
import json,sys
d=json.load(sys.stdin)
d["ok"]=True
d["region"]=sys.argv[1]
if sys.argv[2]:
    d["query"]=sys.argv[2]
d["screen"]=[int(sys.argv[3]),int(sys.argv[4])]
pretty = sys.argv[5]=="1"
if pretty:
    print(json.dumps(d,indent=2))
else:
    print(json.dumps(d,separators=(",",":")))
' "$region" "$query" "$w" "$h" "$pretty"

    hh_session_record "ui.scan" "$(hh_python -c 'import json,sys
print(json.dumps({"region":sys.argv[1],"query":sys.argv[2],"udid":sys.argv[3]}))' "$region" "$query" "$HARNESS_UDID")"
}

cmd_describe() {
    local nested="" at="" max_elements="80" pretty=0 verbose=0
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --nested) nested="--nested"; shift ;;
            --at) at="$2"; shift 2 ;;
            --at=*) at="${1#--at=}"; shift ;;
            --max|--limit) max_elements="$2"; shift 2 ;;
            --max=*) max_elements="${1#--max=}"; shift ;;
            --limit=*) max_elements="${1#--limit=}"; shift ;;
            --pretty) pretty=1; shift ;;
            --verbose) verbose=1; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    hh_pop_udid "$@"
    hh_ensure_target

    local raw; raw=$(ui_get_source_xml) || true
    [[ -n "$raw" ]] || hh_die "wda_unreachable" "WDA returned no source." "Run 'setup'."

    local sz; sz=$(ui_get_screen_size)
    local w h; w=${sz% *}; h=${sz#* }

    local extra_flags=()
    [[ "$verbose" -eq 1 ]] && extra_flags+=(--verbose)
    # describe is intentionally compact even with --pretty=0; we only honor
    # --pretty for the wrapping object below.

    if [[ -n "$at" ]]; then
        local x y
        x=$(echo "$at" | cut -d',' -f1)
        y=$(echo "$at" | cut -d',' -f2)
        echo "$raw" | hh_python "$HARNESS_PY/parse_source.py" --region full $nested \
            --screen-w "$w" --screen-h "$h" \
            --max 1000 ${extra_flags[@]+"${extra_flags[@]}"} \
            | hh_python -c '
import json,sys
d=json.load(sys.stdin)
elements=d.get("elements",[])
x,y=int(sys.argv[1]),int(sys.argv[2])
pretty=sys.argv[3]=="1"
hits=[]
for e in elements:
    f=e["frame"]
    if f[0]<=x<=f[0]+f[2] and f[1]<=y<=f[1]+f[3]:
        hits.append((f[2]*f[3],e))
hits.sort(key=lambda t:t[0])
out={"ok":True,"point":[x,y]}
out["element"]=hits[0][1] if hits else None
out["candidates"]=[h[1] for h in hits[:5]]
print(json.dumps(out, indent=2 if pretty else None,
                 separators=None if pretty else (",",":")))
' "$x" "$y" "$pretty"
    else
        echo "$raw" | hh_python "$HARNESS_PY/parse_source.py" --region full $nested \
            --screen-w "$w" --screen-h "$h" \
            --max "$max_elements" ${extra_flags[@]+"${extra_flags[@]}"} \
            | hh_python -c '
import json,sys
d=json.load(sys.stdin)
d["ok"]=True
pretty=sys.argv[1]=="1"
print(json.dumps(d, indent=2 if pretty else None,
                 separators=None if pretty else (",",":")))
' "$pretty"
    fi
    hh_session_record "ui.describe" "{\"at\":\"$at\",\"nested\":\"${nested:-}\"}"
}

cmd_wait_for() {
    local query=""
    local timeout=10
    local region="full"
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --timeout) timeout="$(echo "$2" | sed 's/s$//')"; shift 2 ;;
            --timeout=*) timeout="$(echo "${1#--timeout=}" | sed 's/s$//')"; shift ;;
            --region) region="$2"; shift 2 ;;
            --region=*) region="${1#--region=}"; shift ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    set -- ${positional[@]+"${positional[@]}"}
    [[ $# -ge 1 ]] || hh_die "usage" "Missing query" "Usage: ios-harness wait-for \"<text>\" [--timeout 10s] [--region full]"
    query="$1"
    hh_pop_udid "${@:2}"
    hh_ensure_target

    local sz; sz=$(ui_get_screen_size)
    local w h; w=${sz% *}; h=${sz#* }
    local started_at; started_at=$(date +%s)
    local deadline=$((started_at + timeout))
    local last_warning=""

    while :; do
        local raw; raw=$(ui_get_source_xml 2>/dev/null || true)
        if [[ -n "$raw" ]]; then
            local out
            out=$(echo "$raw" | hh_python "$HARNESS_PY/parse_source.py" \
                --region "$region" --query "$query" \
                --screen-w "$w" --screen-h "$h" \
                --interactive-only)
            local found
            found=$(echo "$out" | hh_python -c '
import json,sys
d=json.load(sys.stdin)
els=d.get("elements") or []
warn=d.get("warning") or ""
# Only count as "found" when at least one element has a label/name/value
# matching the query AND no warning about off-screen.
print(json.dumps({"hit":bool(els) and not warn,"element": els[0] if els else None,"warning":warn}))
')
            local hit
            hit=$(echo "$found" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["hit"])')
            if [[ "$hit" == "True" ]]; then
                local el
                el=$(echo "$found" | hh_python -c 'import json,sys;print(json.dumps(json.load(sys.stdin)["element"]))')
                hh_python -c '
import json,sys
print(json.dumps({"ok":True,"found":True,"query":sys.argv[1],"element":json.loads(sys.argv[2]),"elapsed_s":int(sys.argv[3])},indent=2))
' "$query" "$el" "$(( $(date +%s) - started_at ))"
                hh_session_record "ui.wait_for" "{\"query\":\"$query\",\"found\":true}"
                return 0
            fi
            last_warning=$(echo "$found" | hh_python -c 'import json,sys;print(json.load(sys.stdin)["warning"])')
        fi
        if [[ $(date +%s) -ge $deadline ]]; then
            break
        fi
        sleep 0.5
    done

    hh_python -c '
import json,sys
out={"ok":False,"error_code":"wait_timeout","query":sys.argv[1],"timeout_s":int(sys.argv[2]),"warning":sys.argv[3] or None}
out["fix"]="Re-screenshot to inspect the screen, swipe to bring the element on-screen, or wait longer."
print(json.dumps(out,indent=2))
' "$query" "$timeout" "$last_warning"
    hh_session_record "ui.wait_for" "{\"query\":\"$query\",\"found\":false}"
    exit 1
}

cmd_wait_for_stable() {
    local timeout=5
    local threshold=0.98
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --timeout) timeout="$(echo "$2" | sed 's/s$//')"; shift 2 ;;
            --timeout=*) timeout="$(echo "${1#--timeout=}" | sed 's/s$//')"; shift ;;
            --threshold) threshold="$2"; shift 2 ;;
            --threshold=*) threshold="${1#--threshold=}"; shift ;;
            *) shift ;;
        esac
    done
    hh_pop_udid "$@"
    hh_ensure_target

    local started_at; started_at=$(date +%s)
    local deadline=$((started_at + timeout))
    local prev_hash="" matches=0
    while :; do
        # Hash the source XML — if structure stops changing, screen is stable.
        local raw h
        raw=$(ui_get_source_xml 2>/dev/null || true)
        if [[ -n "$raw" ]]; then
            h=$(echo "$raw" | hh_python -c '
import sys,hashlib
# Strip volatile attrs (e.g. animation progress or activity-indicator state) before hashing.
import re
s=sys.stdin.read()
s=re.sub(r"\\s+", " ", s)
print(hashlib.sha1(s.encode()).hexdigest())
')
            if [[ -n "$prev_hash" ]] && [[ "$h" == "$prev_hash" ]]; then
                matches=$((matches+1))
                if [[ $matches -ge 2 ]]; then
                    hh_python -c '
import json,sys
print(json.dumps({"ok":True,"stable":True,"elapsed_s":int(sys.argv[1])},indent=2))
' "$(( $(date +%s) - started_at ))"
                    return 0
                fi
            else
                matches=0
            fi
            prev_hash="$h"
        fi
        if [[ $(date +%s) -ge $deadline ]]; then
            hh_python -c '
import json,sys
print(json.dumps({"ok":False,"error_code":"wait_stable_timeout","message":"Screen never stabilized within timeout","timeout_s":int(sys.argv[1])},indent=2))
' "$timeout"
            exit 1
        fi
        sleep 0.6
    done
}

case "${1:-}" in
    scan)            shift; cmd_scan "$@" ;;
    describe)        shift; cmd_describe "$@" ;;
    screen-size)     shift; cmd_screen_size "$@" ;;
    wait-for)        shift; cmd_wait_for "$@" ;;
    wait-for-stable) shift; cmd_wait_for_stable "$@" ;;
    *)               hh_die "usage" "Unknown subcommand for ui.sh: ${1:-}" "Use: scan | describe | screen-size | wait-for | wait-for-stable" ;;
esac
