#!/usr/bin/env python3
"""UI observation and matching, with one source request per observation."""
import argparse
import json
import sys
import time
import xml.etree.ElementTree as ET

from parse_source import parse_source
from wda_request import WDAError, request


class Arguments(argparse.ArgumentParser):
    def error(self, message):
        raise WDAError("usage", message)


def seconds(value):
    value = float(value.removesuffix("s"))
    if value <= 0:
        raise ValueError("Timeout must be positive")
    return value


def run(args):
    deadline = time.monotonic() + args.timeout

    def call(method, path, body=None):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise WDAError("wait_timeout", "UI deadline reached")
        return request(args.base, method, path, body, args.session_file, True, remaining, retry=1)

    if args.command == "screen-size":
        value = call("GET", "/session/{session}/window/size")["value"]
        return {"ok": True, "width": int(value["width"]), "height": int(value["height"])}
    if args.command == "clear-text":
        active = call("GET", "/session/{session}/element/active")["value"]
        elid = active.get("ELEMENT") or active.get("element-6066-11e4-a52e-4f735466cecf")
        if not elid:
            raise WDAError("element_not_found", "No focused editable element")
        call("POST", f"/session/{{session}}/element/{elid}/clear")
        return {"ok": True, "action": "clear-text"}

    queries = args.query or ([args.text] if args.text else [])
    if args.command in ("wait-for", "tap-on") and not (queries or args.identifier):
        raise WDAError("usage", "A query or --identifier is required")
    if len(queries) > 1 and args.command != "scan":
        raise WDAError("usage", "Multiple --query values are supported by scan only")
    previous = None
    started = time.monotonic()
    while True:
        raw = call("GET", "/session/{session}/source")
        result = parse_source(json.dumps(raw), region=args.region, queries=queries,
                              exact=args.exact, identifier=args.identifier,
                              interactive_only=args.command in ("scan", "wait-for", "tap-on"),
                              nested=args.nested or args.command == "wait-for-stable", include_unlabeled=args.include_unlabeled,
                              verbose=args.verbose, max_elements=0 if args.command in ("tap-on", "wait-for-stable") or args.at else args.limit,
                              alerts_only=args.alerts_only)
        if not result.get("ok"):
            raise WDAError(result.get("error_code", "source_parse"), result.get("message", "Invalid source"))
        if args.command in ("scan", "describe"):
            if args.at:
                x, y = map(float, args.at.split(","))
                hits = [e for e in result["elements"] if e["frame"][0] <= x <= e["frame"][0] + e["frame"][2]
                        and e["frame"][1] <= y <= e["frame"][1] + e["frame"][3]]
                hits.sort(key=lambda e: e["frame"][2] * e["frame"][3])
                return {"ok": True, "point": [x, y], "element": hits[0] if hits else None, "candidates": hits[:5]}
            return result
        if args.command == "wait-for-stable":
            if result == previous:
                return {"ok": True, "stable": True, "elapsed_s": round(time.monotonic() - started, 2)}
            previous = result
        elif result.get("matched"):
            if args.command == "wait-for":
                return {"ok": True, "found": True, "query": queries[0] if queries else args.identifier,
                        "element": result["elements"][0], "elapsed_s": round(time.monotonic() - started, 2)}
            elements = [e for e in result["elements"] if e.get("enabled", True)]
            if elements:
                query = (args.identifier or queries[0]).strip().casefold()
                def rank(e):
                    fields = [(e.get(k) or "").casefold() for k in ("label", "name", "value")]
                    exact_rank = fields.index(query) if query in fields else 3
                    type_rank = 0 if e["type"] in ("Button", "TextField", "SecureTextField", "SearchField", "Switch", "Cell", "Key") else 1
                    return exact_rank, type_rank
                elements.sort(key=rank)
                best = elements[0]
                if len(elements) > 1 and rank(best) == rank(elements[1]) and best["center"] != elements[1]["center"]:
                    raise WDAError("element_ambiguous", "Multiple controls match. Narrow --region or use --identifier.")
                x, y = best["center"]
                call("POST", "/session/{session}/actions", {"actions": [{"type": "pointer", "id": "finger1",
                     "parameters": {"pointerType": "touch"}, "actions": [
                         {"type": "pointerMove", "duration": 0, "x": x, "y": y},
                         {"type": "pointerDown", "button": 0}, {"type": "pause", "duration": 80},
                         {"type": "pointerUp", "button": 0}]}]})
                return {"ok": True, "action": "tap", "x": x, "y": y, "label": best.get("label")}
        if args.command == "tap-on" and not args.wait:
            raise WDAError("element_not_found", "No visible, enabled control matched the query")
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise WDAError("wait_stable_timeout" if args.command == "wait-for-stable" else "wait_timeout", "UI condition was not met before the deadline")
        time.sleep(min(0.4, remaining))


def main():
    try:
        ap = Arguments()
        ap.add_argument("base")
        ap.add_argument("session_file")
        ap.add_argument("command")
        ap.add_argument("text", nargs="?")
        ap.add_argument("--query", action="append", default=[])
        ap.add_argument("--identifier")
        ap.add_argument("--exact", action="store_true")
        ap.add_argument("--region", default="full", choices=["full", "top-half", "bottom-half", "top-left", "top-right", "bottom-left", "bottom-right"])
        ap.add_argument("--limit", "--max", type=int, default=30)
        ap.add_argument("--timeout", type=seconds)
        ap.add_argument("--wait", type=seconds)
        ap.add_argument("--at")
        ap.add_argument("--nested", action="store_true")
        ap.add_argument("--include-unlabeled", action="store_true")
        ap.add_argument("--alerts-only", action="store_true")
        ap.add_argument("--pretty", action="store_true")
        ap.add_argument("--verbose", action="store_true")
        args = ap.parse_args()
        if args.limit < 0:
            raise WDAError("usage", "--limit must be non-negative")
        args.timeout = args.wait or args.timeout or {"wait-for": 10, "wait-for-stable": 5}.get(args.command, 30)
        result = run(args)
        print(json.dumps(result, ensure_ascii=False, indent=2 if args.pretty else None,
                         separators=None if args.pretty else (",", ":")))
        return 0
    except WDAError as error:
        print(json.dumps(error.payload, ensure_ascii=False))
    except (ValueError, KeyError, TypeError, ET.ParseError) as error:
        print(json.dumps({"ok": False, "error_code": "source_parse", "message": str(error)}))
    return 1


if __name__ == "__main__":
    sys.exit(main())
