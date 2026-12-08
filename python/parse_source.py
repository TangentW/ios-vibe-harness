#!/usr/bin/env python3
"""Parse WDA's /source XML output (XCUIElementType tree) into a flat list of
elements with normalized fields. Stdlib only.

Usage:
    cat source.xml | python3 parse_source.py [--nested] [--region <name>]
                                             [--query <text>]
                                             [--screen-w W] [--screen-h H]
                                             [--interactive-only]
                                             [--max N]      # cap returned elements (default 30)
                                             [--pretty]     # pretty-print JSON (default: compact)
                                             [--verbose]    # keep all metadata fields

Output is intentionally compact for AI context economy. Each element only
carries fields that are actually informative:

    {
      "type": "Button",
      "label": "Sign In",         // omitted when null/empty
      "name":  "sign_in_btn",     // omitted when same as label or null
      "value": "user@example.com",// omitted when null
      "frame": [x, y, w, h],      // array, not {x,y,w,h}
      "center": [cx, cy]
    }

Removed by default (use --verbose to keep): the always-true `enabled`/`visible`
flags (filtered already), the `accessible` flag (rarely useful), and any null
fields.

Top-level output:
    {"elements":[...], "warning"?:"...", "truncated"?:true, "total":N}
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import xml.etree.ElementTree as ET
from typing import Optional

INTERACTIVE_TYPES = {
    "Button",
    "Cell",
    "Switch",
    "TextField",
    "SecureTextField",
    "Link",
    "SearchField",
    "Slider",
    "Picker",
    "PickerWheel",
    "TabBar",
    "Tab",
    "MenuItem",
    "MenuButton",
    "Image",
    "Icon",
    "PopUpButton",
    "Toolbar",
    "ToolbarButton",
    "RadioButton",
    "Checkbox",
    "DatePicker",
    "Stepper",
    "Key",
    "Keyboard",
    "ActivityIndicator",
}


def normalize_type(s: str) -> str:
    return re.sub(r"^XCUIElementType", "", s or "")


def to_bool(s: Optional[str]) -> bool:
    return (s or "").lower() == "true"


def region_box(name: str, w: int, h: int) -> tuple[int, int, int, int]:
    name = (name or "full").lower()
    if name == "full":
        return 0, 0, w, h
    if name == "top-half":
        return 0, 0, w, h // 2
    if name == "bottom-half":
        return 0, h // 2, w, h
    if name == "top-left":
        return 0, 0, w // 2, h // 2
    if name == "top-right":
        return w // 2, 0, w, h // 2
    if name == "bottom-left":
        return 0, h // 2, w // 2, h
    if name == "bottom-right":
        return w // 2, h // 2, w, h
    return 0, 0, w, h


def to_element(e: ET.Element, verbose: bool) -> dict:
    a = e.attrib
    try:
        x = int(float(a.get("x", "0")))
        y = int(float(a.get("y", "0")))
        w = int(float(a.get("width", "0")))
        h = int(float(a.get("height", "0")))
    except ValueError:
        x = y = w = h = 0
    label = (a.get("label") or "").strip() or None
    name = (a.get("name") or "").strip() or None
    value = (a.get("value") or "").strip() or None
    enabled = to_bool(a.get("enabled"))
    visible = (
        to_bool(a.get("visible"))
        if a.get("visible") is not None
        else (w > 0 and h > 0)
    )
    accessible = to_bool(a.get("accessible"))

    el: dict = {
        "type": normalize_type(e.tag),
        "frame": [x, y, w, h],
        "center": [x + w // 2, y + h // 2],
    }
    if label:
        el["label"] = label
    # Drop name when it duplicates label (very common — accessibility-id == label).
    if name and name != label:
        el["name"] = name
    if value and value != label:
        el["value"] = value
    if verbose:
        el["enabled"] = enabled
        el["visible"] = visible
        if accessible:
            el["accessible"] = True
    else:
        # Only call out the unusual states.
        if not enabled:
            el["enabled"] = False
    return el


def in_box(el: dict, box: tuple[int, int, int, int]) -> bool:
    cx, cy = el["center"][0], el["center"][1]
    x0, y0, x1, y1 = box
    return x0 <= cx <= x1 and y0 <= cy <= y1


def text_haystack(el: dict) -> str:
    return " | ".join(filter(None, [el.get("label"), el.get("name"), el.get("value")])).lower()


def parse_source(raw, *, region="full", queries=(), exact=False, identifier=None,
                 screen_w=None, screen_h=None, interactive_only=False, nested=False,
                 include_unlabeled=False, max_elements=30, verbose=False, alerts_only=False):
    if raw.lstrip().startswith("{"):
        obj = json.loads(raw)
        if obj.get("ok") is False:
            return obj
        raw = obj.get("value")
    if not isinstance(raw, str) or not raw.strip():
        raise ValueError("WDA returned no UI source")
    root = ET.fromstring(raw)
    for node in root.iter():
        if normalize_type(node.tag) in ("Application", "Window"):
            frame = to_element(node, False)["frame"]
            if frame[2] > 0 and frame[3] > 0:
                screen_w, screen_h = frame[2:]
                break
    if not screen_w or not screen_h:
        raise ValueError("UI source has no screen dimensions")
    box = region_box(region, screen_w, screen_h)
    roots = [root]
    if alerts_only:
        roots = [node for node in root.iter() if normalize_type(node.tag) in ("Alert", "Sheet")]
    visible = []
    offscreen = []
    seen = set()
    for subtree in roots:
        for node in subtree.iter():
            if not node.tag.startswith("XCUIElementType"):
                continue
            el = to_element(node, verbose)
            if min(el["frame"][2:]) <= 0:
                continue
            interactive = el["type"] in INTERACTIVE_TYPES or el["type"] == "StaticText"
            if interactive_only and not interactive:
                continue
            if not any(el.get(k) for k in ("label", "name", "value")):
                if not nested and not (include_unlabeled and interactive and el["type"] != "StaticText"):
                    continue
                if not nested:
                    el["unlabeled"] = True
            # Equal text in different rows represents different controls.
            key = (el["type"], tuple(el["frame"]), el.get("label"), el.get("name"), el.get("value"))
            if key in seen:
                continue
            seen.add(key)
            is_visible = node.attrib.get("visible", "true").lower() == "true"
            (visible if in_box(el, box) and is_visible else offscreen).append(el)

    def limited(elements):
        result = {"elements": elements[:max_elements] if max_elements else elements}
        if max_elements and len(elements) > max_elements:
            result.update(truncated=True, total=len(elements))
        return result

    def match(query):
        q = query.strip().casefold()
        def matches(el):
            if identifier is not None:
                return (el.get("name") or el.get("label") or "").casefold() == q
            fields = [(el.get(k) or "").casefold() for k in ("label", "name", "value")]
            return q in fields if exact else any(q in field for field in fields)
        hits = [el for el in visible if matches(el)]
        result = {"query": query, "matched": bool(hits), **limited(hits)}
        if not hits:
            hidden = [el for el in offscreen if matches(el)]
            result["warning"] = "offscreen" if hidden else "not_found"
            result["nearby"] = list(dict.fromkeys(el.get("label") or el.get("name") or "" for el in visible))[:3]
        return result

    result = {"ok": True, "region": region, "screen": [screen_w, screen_h]}
    query_list = [identifier] if identifier is not None else list(queries)
    if len(query_list) == 1:
        result.update(match(query_list[0]))
    elif query_list:
        result["results"] = [match(query) for query in query_list]
        result["matched"] = all(item["matched"] for item in result["results"])
    else:
        result.update(limited(visible))
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--region", default="full", choices=["full", "top-half", "bottom-half", "top-left", "top-right", "bottom-left", "bottom-right"])
    ap.add_argument("--query", action="append", default=[])
    ap.add_argument("--exact", action="store_true")
    ap.add_argument("--identifier")
    ap.add_argument("--screen-w", type=int)
    ap.add_argument("--screen-h", type=int)
    ap.add_argument("--interactive-only", action="store_true")
    ap.add_argument("--nested", action="store_true")
    ap.add_argument("--include-unlabeled", action="store_true")
    ap.add_argument("--alerts-only", action="store_true")
    ap.add_argument("--max", type=int, default=30)
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--pretty", action="store_true")
    args = ap.parse_args()
    try:
        result = parse_source(sys.stdin.read(), region=args.region, queries=args.query,
                              exact=args.exact, identifier=args.identifier,
                              screen_w=args.screen_w, screen_h=args.screen_h,
                              interactive_only=args.interactive_only, nested=args.nested,
                              include_unlabeled=args.include_unlabeled, max_elements=args.max,
                              verbose=args.verbose, alerts_only=args.alerts_only)
    except (ValueError, ET.ParseError) as error:
        result = {"ok": False, "error_code": "source_parse", "message": str(error)}
    print(json.dumps(result, ensure_ascii=False, indent=2 if args.pretty else None,
                     separators=None if args.pretty else (",", ":")))
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    sys.exit(main())
