#!/usr/bin/env python3
"""Compare CLI overhead against the same local WDA fixture, without device latency."""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time
from test_harness import Server, SIM, source, element, ROOT


def measure(cli, server, rounds, batch):
    with tempfile.TemporaryDirectory() as temp:
        home = Path(temp)
        (home / 'run').mkdir()
        (home / 'state.json').write_text(json.dumps({'current_udid': SIM, 'current_kind': 'simulator', f'screen_{SIM}': '402 874'}))
        (home / 'run' / f'wda-session-{SIM}.id').write_text('fresh')
        env = dict(os.environ, IOS_HARNESS_HOME=str(home), IOS_HARNESS_WDA_PORT=str(server.server_port), PYTHONDONTWRITEBYTECODE='1')
        groups = {
            'scan': [['scan', '--query', 'Email']],
            'three_checks': [['scan', '--query', 'Email', '--query', 'Password', '--query', 'Continue']] if batch else [['scan', '--query', q] for q in ('Email', 'Password', 'Continue')],
            'wait_tap_wait': [['tap-on', 'Continue', '--wait', '2s'], ['wait-for', 'Email']] if batch else [['wait-for', 'Continue'], ['tap-on', 'Continue'], ['wait-for', 'Email']],
        }
        result = {}
        for name, commands in groups.items():
            times, counts = [], []
            for _ in range(rounds):
                server.calls.clear()
                start = time.monotonic()
                for command in commands:
                    proc = subprocess.run([str(cli), *command], env=env, capture_output=True, text=True, check=True)
                    assert json.loads(proc.stdout)['ok']
                times.append(time.monotonic() - start)
                counts.append(len(server.calls))
            result[name] = {'median_s': round(statistics.median(times), 4), 'requests': statistics.median(counts), 'samples_s': [round(t, 4) for t in times]}
        return result


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--before', required=True, type=Path)
    ap.add_argument('--rounds', type=int, default=5)
    args = ap.parse_args()
    server = Server()
    server.source = source(element('Email'), element('Password', 200), element('Continue', 300))
    try:
        result = {'method': 'same local HTTP fixture; warm session; median; no device latency', 'rounds': args.rounds,
                  'before': measure(args.before / 'bin/ios-harness', server, args.rounds, False),
                  'after': measure(ROOT / 'bin/ios-harness', server, args.rounds, True)}
        print(json.dumps(result, indent=2))
    finally:
        server.close()
