#!/usr/bin/env python3
"""Match a parsed UI element list against the popup rule catalog.

Usage:
    python3 popup_match.py --rules data/popup_rules.json --policy auto|allow|deny < scan.json

Input on stdin: JSON object {"elements": [...]} (the same shape parse_source.py
produces).

Output JSON:
    {"found": false}
    OR
    {
      "found": true,
      "category": "permission_location",
      "policy": "auto",
      "decision": "allow",
      "label": "Allow While Using App",
      "tap_x": 200, "tap_y": 480,
      "element": {...}
    }

A popup is "detected" when at least one element's label/name matches a rule's
"signal" pattern AND at least one element matches one of its "buttons".
"""
from __future__ import annotations

import argparse
import json
import re
import sys


def matches_any(haystack: str, patterns: list[str]) -> bool:
    h = haystack.lower()
    for p in patterns:
        if re.search(p.lower(), h):
            return True
    return False


def find_button(elements: list[dict], names: list[str]) -> dict | None:
    labels = {name.casefold() for name in names}
    for element in elements:
        if element.get("enabled") is False or element.get("type") not in {"Button", "Cell", "Link", "Key", "MenuItem"}:
            continue
        if any((element.get(field) or "").strip().casefold() in labels for field in ("label", "name", "value")):
            return element
    return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--rules", required=True)
    ap.add_argument("--policy", choices=["auto", "allow", "deny"], default="auto")
    args = ap.parse_args()

    try:
        rules = json.load(open(args.rules))["rules"]
    except Exception as e:
        print(json.dumps({"ok": False, "error_code": "rules_load", "message": str(e)}))
        return 1

    try:
        data = json.load(sys.stdin)
    except Exception as e:
        print(json.dumps({"ok": False, "error_code": "input_parse", "message": str(e)}))
        return 1

    elements: list[dict] = data.get("elements", [])
    if not elements:
        print(json.dumps({"found": False}))
        return 0

    haystack = " | ".join(
        " ".join(filter(None, [e.get("label"), e.get("name"), e.get("value")])) for e in elements
    )

    for rule in rules:
        signals: list[str] = rule.get("signals", [])
        if not matches_any(haystack, signals):
            continue
        # Pick which button to tap based on policy.
        if args.policy == "allow":
            order = ["allow"]
        elif args.policy == "deny":
            order = ["deny"]
        else:  # auto
            preferred = rule.get("auto", "default")
            order = [preferred]

        chosen = None
        decision = None
        for kind in order:
            names = rule.get("buttons", {}).get(kind, [])
            if not names:
                continue
            btn = find_button(elements, names)
            if btn:
                chosen = btn
                decision = kind
                break
        if not chosen:
            continue
        # Accept both schemas: dict {x,y} / {x,y,w,h} (verbose) and array [x,y]/[x,y,w,h] (compact).
        c = chosen.get("center")
        if isinstance(c, list) and len(c) >= 2:
            x, y = c[0], c[1]
        elif isinstance(c, dict):
            x = c.get("x")
            y = c.get("y")
        else:
            x = y = None
        if x is None or y is None:
            f = chosen.get("frame", {})
            if isinstance(f, list) and len(f) >= 4:
                x = f[0] + f[2] // 2
                y = f[1] + f[3] // 2
            elif isinstance(f, dict):
                x = f.get("x", 0) + f.get("w", 0) // 2
                y = f.get("y", 0) + f.get("h", 0) // 2
            else:
                x = y = 0
        print(
            json.dumps(
                {
                    "found": True,
                    "category": rule.get("id", "unknown"),
                    "policy": args.policy,
                    "decision": decision,
                    "label": (chosen.get("label") or chosen.get("name") or chosen.get("value")),
                    "tap_x": int(x),
                    "tap_y": int(y),
                    "element": chosen,
                }
            )
        )
        return 0

    print(json.dumps({"found": False}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
