#!/usr/bin/env python3
"""Run long-lived capture/runner processes in their own session."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

mode, pidfile, *args = sys.argv[1:]
if mode == "start":
    logfile, *command = args
    with open(logfile, "ab", buffering=0) as output:
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=output,
                                 stderr=output, start_new_session=True, close_fds=True)
    Path(pidfile).write_text(str(child.pid))
elif mode == "stop":
    pid = int(Path(pidfile).read_text())
    try:
        os.killpg(pid, getattr(signal, "SIG" + args[0]))
    except ProcessLookupError:
        # Older harness releases did not start a separate process group.
        try:
            os.kill(pid, getattr(signal, "SIG" + args[0]))
        except ProcessLookupError:
            sys.exit(0)
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        status = subprocess.run(["ps", "-p", str(pid), "-o", "stat="], capture_output=True, text=True).stdout.strip()
        if not status or status.startswith("Z"):
            sys.exit(0)
        time.sleep(0.1)
    sys.exit(1)
else:
    sys.exit("Expected start or stop")
