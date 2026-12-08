#!/usr/bin/env python3
"""Collect crash reports with the supported CoreDevice file domain."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time


def matches(path, bundle):
    if not bundle:
        return True
    with open(path, errors="replace") as stream:
        header = stream.read(65536)
    # IPS starts with JSON metadata; legacy .crash has an Identifier line.
    try:
        meta = json.loads(header.splitlines()[0])
        if meta.get("bundleID") == bundle:
            return True
    except (ValueError, IndexError):
        pass
    return any(line.strip() == f"Identifier: {bundle}" or
               line.split(":", 1)[-1].strip() == bundle and line.startswith("Identifier:")
               for line in header.splitlines()) or f'"CFBundleIdentifier" : "{bundle}"' in header


def collect(args):
    output = Path(args.directory)
    output.mkdir(parents=True, exist_ok=True)
    files = []
    deadline = time.monotonic() + 60

    def device(*command):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Crash report collection exceeded 60 seconds")
        proc = subprocess.run(["xcrun", "devicectl", "device", *command, "--device", args.udid, "--quiet"],
                              capture_output=True, text=True, timeout=remaining)
        if proc.returncode:
            raise RuntimeError(proc.stderr.strip()[-500:] or "devicectl failed")
        return proc.stdout

    if args.kind == "physical":
        raw = device("info", "files", "--domain-type", "systemCrashLogs", "--json-output", "/dev/stdout")
        reports = json.loads(raw)["result"]["files"]
        reports = sorted((r for r in reports if Path(r["relativePath"]).suffix in (".ips", ".crash")),
                         key=lambda r: r.get("metadata", {}).get("lastModDate", ""), reverse=True)
        with tempfile.TemporaryDirectory(dir=output) as temp:
            for report in reports:
                source = report["relativePath"]
                local = Path(temp) / Path(source).name
                device("copy", "from", "--domain-type", "systemCrashLogs", "--source", source, "--destination", str(local))
                if matches(local, args.bundle):
                    destination = output / local.name
                    os.replace(local, destination)
                    files.append(str(destination))
                    if args.mode == "latest":
                        break
                else:
                    local.unlink()
    else:
        source = Path.home() / "Library/Logs/DiagnosticReports"
        reports = sorted((p for p in source.glob("*") if p.suffix in (".ips", ".crash")), key=lambda p: p.stat().st_mtime, reverse=True)
        for report in reports:
            if matches(report, args.bundle):
                destination = output / report.name
                shutil.copy2(report, destination)
                files.append(str(destination))
                if args.mode == "latest":
                    break
    return {"ok": True, "count": len(files), "files": files, "folder": str(output) if files else None,
            "source": "systemCrashLogs" if args.kind == "physical" else "host DiagnosticReports"}


def main():
    ap = argparse.ArgumentParser()
    for key in ("kind", "udid", "directory", "mode", "bundle"):
        ap.add_argument("--" + key, required=True)
    args = ap.parse_args()
    try:
        print(json.dumps(collect(args), ensure_ascii=False, separators=(",", ":")))
        return 0
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"ok": False, "error_code": "crashlog_failed", "message": str(error)}))
        return 1


if __name__ == "__main__":
    sys.exit(main())
