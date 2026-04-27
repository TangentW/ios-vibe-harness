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
from typing import Iterator, Optional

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


def walk(node: ET.Element) -> Iterator[ET.Element]:
    yield node
    for child in node:
        yield from walk(child)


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


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--region", default="full")
    ap.add_argument("--query", default="")
    ap.add_argument("--screen-w", type=int, default=393)
    ap.add_argument("--screen-h", type=int, default=852)
    ap.add_argument("--interactive-only", action="store_true")
    ap.add_argument("--nested", action="store_true",
                    help="Keep unlabeled container nodes (otherwise dropped)")
    ap.add_argument("--include-unlabeled", action="store_true",
                    help="Keep tappable elements (Button/Cell/Switch/...) even when "
                         "they have no label/name/value. Useful for SwiftUI apps that "
                         "skip accessibilityLabel.")
    ap.add_argument("--max", dest="max_elements", type=int, default=30,
                    help="Cap elements in output; remainder summarized as truncated=true")
    ap.add_argument("--pretty", action="store_true",
                    help="Pretty-print JSON (default: compact, AI-friendly)")
    ap.add_argument("--verbose", action="store_true",
                    help="Keep all metadata fields (enabled/visible/accessible)")
    args = ap.parse_args()

    raw = sys.stdin.read()
    if not raw.strip():
        out = {"elements": [], "warning": "Empty source from WDA. Is the screen rendering?"}
        print(json.dumps(out, indent=2 if args.pretty else None,
                         separators=(",", ":") if not args.pretty else None))
        return 0

    if raw.lstrip().startswith("{"):
        try:
            obj = json.loads(raw)
            raw = obj.get("value", "") if isinstance(obj.get("value"), str) else json.dumps(obj.get("value"))
        except Exception:
            pass

    try:
        root = ET.fromstring(raw)
    except ET.ParseError as e:
        m = re.search(r"<XCUIElementType[^>]*?[\s\S]+?</XCUIElementType\w+>", raw)
        if not m:
            print(json.dumps({"ok": False, "error_code": "source_parse", "message": f"Failed to parse: {e}"}))
            return 1
        try:
            root = ET.fromstring(m.group(0))
        except ET.ParseError as e2:
            print(json.dumps({"ok": False, "error_code": "source_parse", "message": f"Failed to parse: {e2}"}))
            return 1

    box = region_box(args.region, args.screen_w, args.screen_h)
    q = args.query.strip().lower()

    visible_in_region: list[dict] = []
    matches_query: list[dict] = []
    matches_query_offscreen: list[dict] = []

    for node in walk(root):
        if not node.tag.startswith("XCUIElementType"):
            continue
        el = to_element(node, args.verbose)
        if el["frame"][2] == 0 or el["frame"][3] == 0:
            continue
        is_interactive = el["type"] in INTERACTIVE_TYPES or el["type"] == "StaticText"
        # Drop unlabeled elements by default. Two opt-ins to keep them:
        #   --nested              keep ALL unlabeled nodes (containers + leaves)
        #   --include-unlabeled   keep ONLY unlabeled tappable types (Button, Cell, ...)
        #                         — much more targeted; useful for SwiftUI apps that
        #                         omit accessibilityLabel on icon buttons.
        if not (el.get("label") or el.get("name") or el.get("value")):
            if args.nested:
                pass
            elif args.include_unlabeled and is_interactive and el["type"] != "StaticText":
                # Tag it so the caller can recognize unlabeled buttons in the output.
                el["unlabeled"] = True
            else:
                continue
        in_region = in_box(el, box)
        if args.interactive_only and not is_interactive:
            continue
        # Re-check visibility/enabled from the original node attributes.
        a = node.attrib
        v = to_bool(a.get("visible")) if a.get("visible") is not None else True
        en = to_bool(a.get("enabled"))
        if in_region and v and (en or el["type"] == "StaticText"):
            visible_in_region.append(el)
        if q:
            hay = text_haystack(el)
            if q in hay:
                if in_region and v:
                    matches_query.append(el)
                else:
                    matches_query_offscreen.append(el)

    # De-duplicate: containers + their leaf often share label/frame; keep the smallest.
    def dedup(elements: list[dict]) -> list[dict]:
        seen: dict[tuple, dict] = {}
        for el in elements:
            key = (el.get("label"), el.get("name"), el.get("value"))
            if not any(key):
                key = ("", "", "", el["type"], tuple(el["frame"]))
            cur = seen.get(key)
            area = el["frame"][2] * el["frame"][3]
            if cur is None or area < cur["frame"][2] * cur["frame"][3]:
                seen[key] = el
        return list(seen.values())

    out: dict = {}
    warning = None
    if q:
        if matches_query:
            chosen = dedup(matches_query)
        elif matches_query_offscreen:
            chosen = dedup(matches_query_offscreen)
            warning = (
                f"Element matching '{args.query}' is off-screen or in a different region. "
                "Swipe to bring it into view, then re-scan."
            )
        else:
            chosen = dedup(visible_in_region)
            warning = f"No element matching '{args.query}'. Showing visible interactive elements in the region."
    else:
        chosen = dedup(visible_in_region)

    total = len(chosen)
    if args.max_elements and total > args.max_elements:
        out["elements"] = chosen[: args.max_elements]
        out["truncated"] = True
        out["total"] = total
    else:
        out["elements"] = chosen
        if total != len(out["elements"]):
            out["total"] = total
    if warning:
        out["warning"] = warning

    if args.pretty:
        print(json.dumps(out, indent=2))
    else:
        print(json.dumps(out, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())
