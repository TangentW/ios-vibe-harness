#!/usr/bin/env python3
"""Finish session-owned captures before producing a verified archive."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import zipfile

from recording import validate_movie


def archive(folder, runtime):
    folder = folder.resolve()
    for pathfile in runtime.glob("*.path"):
        path = Path(pathfile.read_text().strip()).resolve()
        if folder not in path.parents:
            continue
        pidfile = pathfile.with_suffix(".pid")
        if pidfile.exists():
            signal = "INT" if pathfile.name.startswith("record-") else "TERM"
            subprocess.run([sys.executable, str(Path(__file__).with_name("background.py")), "stop", str(pidfile), signal], check=True)
            if signal == "INT":
                validate_movie(path)
            pidfile.unlink()
        pathfile.unlink()
    # A failed explicit stop may already have removed its runtime PID/path files.
    movies = set(folder.rglob('*.mp4'))
    movies.update(sidecar.with_suffix('') for sidecar in folder.rglob('*.mp4.json'))
    for movie in movies:
        validate_movie(movie)
    with (folder / "transcript.jsonl").open("a") as stream:
        stream.write(json.dumps({"ts": time.time(), "kind": "session.stop"}) + "\n")
    destination = folder.with_name(folder.name + ".zip")
    counts = {}
    with tempfile.NamedTemporaryFile(dir=folder.parent, suffix=".zip", delete=False) as temp:
        temporary = Path(temp.name)
    try:
        with zipfile.ZipFile(temporary, "w", zipfile.ZIP_DEFLATED) as zipped:
            for path in folder.rglob("*"):
                if path.is_file():
                    zipped.write(path, path.relative_to(folder.parent))
                    ext = path.suffix.lstrip(".") or "other"
                    counts[ext] = counts.get(ext, 0) + 1
        with zipfile.ZipFile(temporary) as zipped:
            if zipped.testzip():
                raise RuntimeError("Archive verification failed")
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)
    return {"ok": True, "action": "session_stop", "path": str(folder), "zip": str(destination), "artifacts": counts}


if __name__ == "__main__":
    try:
        print(json.dumps(archive(Path(sys.argv[1]), Path(sys.argv[2])), ensure_ascii=False))
    except (OSError, RuntimeError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        print(json.dumps({"ok": False, "error_code": "session_archive_failed", "message": str(error)}))
        sys.exit(1)
