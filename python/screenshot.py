#!/usr/bin/env python3
"""Capture once, publish a full image and a readable preview atomically."""
import argparse
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid

from wda_request import WDAError, request


def command(args, timeout=20):
    result = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or result.stdout.strip() or "Image command failed")
    return result.stdout


def dimensions(path):
    output = command(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)])
    values = {}
    for line in output.splitlines():
        key, sep, value = line.strip().partition(": ")
        if sep and key in ("pixelWidth", "pixelHeight"):
            values[key] = int(value)
    return [values["pixelWidth"], values["pixelHeight"]]


def capture(args):
    folder = Path(args.directory)
    folder.mkdir(parents=True, exist_ok=True)
    name = Path(args.name or "screenshot").name
    stem = f"{name}-{uuid.uuid4().hex[:12]}"
    full = folder / f"{stem}.png"
    logical = None
    origin = [0, 0]
    backend = "file"
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        work = Path(temp)
        captured = work / "capture.png"
        if args.source:
            source = Path(args.source).resolve(strict=True)
            meta = Path(str(source) + ".json")
            if meta.exists():
                previous = json.loads(meta.read_text())
                logical = previous.get("logical_size")
                origin = previous.get("origin", origin)
            command(["sips", "-s", "format", "png", str(source), "--out", str(captured)])
        else:
            backend = "simctl" if args.kind == "simulator" else "devicectl"
            native = ["xcrun", "simctl", "io", args.udid, "screenshot", "--type=png", str(captured)]
            if args.kind == "physical":
                native = ["xcrun", "devicectl", "device", "capture", "screenshot", "--device", args.udid, "--destination", str(captured), "--timeout", "10", "--quiet"]
            try:
                command(native, timeout=12)
            except (RuntimeError, subprocess.TimeoutExpired) as native_error:
                if not args.base:
                    raise RuntimeError(str(native_error))
                backend = "wda"
                value = request(args.base, "GET", "/session/{session}/screenshot", session_file=args.session_file,
                                ensure_session=True, timeout=20)["value"]
                captured.write_bytes(base64.b64decode(value, validate=True))
                # WDA may encode JPEG or HEIC according to its configuration.
                command(["sips", "-s", "format", "png", str(captured), "--out", str(work / "full.png")])
                captured = work / "full.png"
            if args.kind == "physical":
                try:
                    display_data = json.loads(command(["xcrun", "devicectl", "device", "info", "displays", "--device", args.udid, "--quiet", "--json-output", "/dev/stdout", "--timeout", "5"]))
                    display = next(d for d in display_data["result"]["displays"] if d.get("primary"))
                    pixel_size = dimensions(captured)
                    logical = [round(value / display["pointScale"]) for value in pixel_size]
                except (RuntimeError, ValueError, KeyError, StopIteration, subprocess.TimeoutExpired):
                    pass
            if args.base and logical is None:
                try:
                    size = request(args.base, "GET", "/session/{session}/window/size", session_file=args.session_file,
                                   ensure_session=True, timeout=2, retry=1)["value"]
                    logical = [int(size["width"]), int(size["height"])]
                except WDAError:
                    pass
        size = dimensions(captured)
        original_size = size
        if args.source and Path(str(Path(args.source).resolve()) + ".json").exists():
            original_size = previous.get("original_size", size)
        if args.crop:
            x, y, width, height = map(int, args.crop.split(","))
            if x < 0 or y < 0 or width <= 0 or height <= 0 or x + width > size[0] or y + height > size[1]:
                raise ValueError("Crop must lie inside the source image, in pixels")
            command(["sips", "--cropToHeightWidth", str(height), str(width), "--cropOffset", str(y), str(x), str(captured)])
            origin = [origin[0] + x, origin[1] + y]
            size = dimensions(captured)
        preview = None
        preview_size = None
        if not args.no_small:
            preview = folder / f"{stem}-sm.{args.inline_format}"
            small = work / preview.name
            edge = max(1, int(max(size) / args.inline_scale)) if args.inline_scale else min(max(size), args.preview_max)
            command(["sips", "-s", "format", args.inline_format, "-s", "formatOptions", str(args.inline_quality),
                     "--resampleHeightWidthMax", str(edge), str(captured), "--out", str(small)])
            preview_size = dimensions(small)
        result = {"ok": True, "path": str(full), "path_small": str(preview) if preview else None,
                  "preview_path": str(preview or full), "size": size, "preview_size": preview_size or size,
                  "logical_size": logical, "origin": origin, "original_size": original_size, "backend": backend}
        if logical:
            result["preview_to_points"] = [size[i] / result["preview_size"][i] * logical[i] / original_size[i] for i in (0, 1)]
            result["origin_points"] = [origin[i] * logical[i] / original_size[i] for i in (0, 1)]
        os.replace(captured, full)
        if preview:
            os.replace(small, preview)
        result["small_bytes"] = preview.stat().st_size if preview else 0
        if args.inline:
            encoded = base64.b64encode((preview or full).read_bytes()).decode()
            if len(encoded) > args.inline_max:
                result["inline_dropped"] = True
            else:
                result.update(image_base64=encoded, mime="image/jpeg" if preview and args.inline_format == "jpeg" else "image/png")
        Path(str(full) + ".json").write_text(json.dumps({k: v for k, v in result.items() if k != "image_base64"}))
        return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid", default="")
    ap.add_argument("--kind", default="")
    ap.add_argument("--base", default="")
    ap.add_argument("--session-file")
    ap.add_argument("--directory", required=True)
    ap.add_argument("--name", default="")
    ap.add_argument("--from", dest="source")
    ap.add_argument("--crop")
    ap.add_argument("--small", action="store_true")
    ap.add_argument("--no-small", "--no-resize", dest="no_small", action="store_true")
    ap.add_argument("--inline", action="store_true")
    ap.add_argument("--preview-max", type=int, default=1280)
    ap.add_argument("--inline-scale", type=int)
    ap.add_argument("--inline-quality", type=int, default=70)
    ap.add_argument("--inline-format", choices=["jpeg", "png"], default="jpeg")
    ap.add_argument("--inline-max", type=int, default=200000)
    args = ap.parse_args()
    try:
        if args.preview_max <= 0 or (args.inline_scale is not None and args.inline_scale <= 0) or not 1 <= args.inline_quality <= 100:
            raise ValueError("Invalid preview dimensions or quality")
        print(json.dumps(capture(args), ensure_ascii=False, separators=(",", ":")))
        return 0
    except WDAError as error:
        print(json.dumps(error.payload))
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"ok": False, "error_code": "screenshot_failed", "message": str(error)}))
    return 1


if __name__ == "__main__":
    sys.exit(main())
