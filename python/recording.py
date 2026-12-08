#!/usr/bin/env python3
"""Supervise physical-device MJPEG recording and verify capture completion."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
from urllib.parse import urlsplit

from wda_request import request, WDAError


def save_status(path, data):
    destination = Path(str(path) + '.json')
    temporary = destination.with_suffix('.tmp')
    temporary.write_text(json.dumps(data))
    os.replace(temporary, destination)


def read_status(path):
    try:
        return json.loads(Path(str(path) + '.json').read_text())
    except FileNotFoundError:
        return {}


def validate_movie(path):
    path = Path(path)
    status = read_status(path)
    if status and status.get('status') != 'complete':
        raise RuntimeError(status.get('message') or 'Recording did not finish successfully')
    if not path.is_file() or path.stat().st_size == 0:
        raise RuntimeError(f'Recording is empty: {path}')
    result = {'ok': True, 'action': 'record_stop', 'path': str(path), 'size': path.stat().st_size}
    if status:
        result.update({key: status[key] for key in ('backend', 'fps', 'audio', 'video_size')})
    return result


def wait_ready(path):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        status = read_status(path)
        if status.get('status') == 'recording':
            return
        if status.get('status') == 'failed':
            raise RuntimeError(status['message'])
        time.sleep(.1)
    raise RuntimeError('No encoded video frame received within 12 seconds; check WDA MJPEG connectivity')


def record(path, base, session_file, port):
    status = {'backend': 'wda-mjpeg', 'fps': 10, 'audio': False, 'status': 'starting'}
    save_status(path, status)
    stopping = False
    child = None
    frames = 0

    def stop(_signum, _frame):
        nonlocal stopping
        # background.py signals the whole group, including FFmpeg.
        stopping = True

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    try:
        size = request(base, 'GET', '/session/{session}/window/size',
                       session_file=session_file, ensure_session=True, timeout=3)['value']
        # Logical dimensions may be smaller than native frames; fill a 1280px canvas.
        scale = 1280 / max(size['width'], size['height'])
        width, height = (max(2, int(size[key] * scale) // 2 * 2) for key in ('width', 'height'))
        status['video_size'] = [width, height]
        host = urlsplit(base).hostname
        host = f'[{host}]' if ':' in host else host
        url = f'http://{host}:{int(port)}/'
        # Keep the initial canvas on rotation, fitting later frames without distortion.
        filters = (f'fps=10,scale={width}:{height}:force_original_aspect_ratio=decrease:'
                   f'force_divisible_by=2,pad={width}:{height}:(ow-iw)/2:(oh-ih)/2')
        command = ['ffmpeg', '-hide_banner', '-loglevel', 'warning', '-nostdin', '-y',
                   '-rw_timeout', '5000000', '-use_wallclock_as_timestamps', '1',
                   '-probesize', '32', '-analyzeduration', '0', '-f', 'mpjpeg', '-i', url,
                   '-an', '-vf', filters, '-c:v', 'libx264', '-preset', 'ultrafast',
                   '-crf', '23', '-pix_fmt', 'yuv420p', '-threads', '2',
                   '-movflags', '+faststart', '-stats_period', '0.1', '-progress', 'pipe:1', path]
        # The device tunnel is local; host HTTP proxy settings must not intercept it.
        env = {key: value for key, value in os.environ.items() if not key.lower().endswith('_proxy')}
        if stopping:
            raise RuntimeError('Recording stopped before startup completed')
        child = subprocess.Popen(command, stdout=subprocess.PIPE, text=True, env=env)
        if stopping:
            child.send_signal(signal.SIGINT)
        for line in child.stdout:
            if line.startswith('frame='):
                frames = int(line.partition('=')[2])
                if frames > 0 and status['status'] == 'starting':
                    status['status'] = 'recording'
                    save_status(path, status)
        code = child.wait()
        if not stopping or code not in (0, 255) or not frames:
            raise RuntimeError(f'FFmpeg stopped unexpectedly (exit {code}, frames {frames}); inspect the recording log')
        status.update(status='complete', frames=frames)
    except (OSError, ValueError, KeyError, RuntimeError, WDAError) as error:
        status.update(status='failed', message=str(error))
    finally:
        if child is not None:
            if child.poll() is None:
                child.send_signal(signal.SIGINT)
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
            child.stdout.close()
        save_status(path, status)
    return 0 if status['status'] == 'complete' else 1


def main():
    mode, path, *args = sys.argv[1:]
    try:
        if mode == 'run':
            return record(path, *args)
        if mode == 'wait':
            wait_ready(path)
        elif mode == 'validate':
            print(json.dumps(validate_movie(path)))
        return 0
    except (OSError, ValueError, RuntimeError) as error:
        print(json.dumps({'ok': False, 'error_code': 'record_start_failed' if mode == 'wait' else 'record_failed',
                          'message': str(error)}))
        return 1


if __name__ == '__main__':
    sys.exit(main())
