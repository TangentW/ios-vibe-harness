"""Exercise real FFmpeg against a local WDA/MJPEG fixture; no phone required."""
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
PHONE = '00008150-0000000000000001'


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path != '/':
            value = {'ready': True} if self.path == '/status' else {'width': 402, 'height': 874}
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps({'value': value}).encode())
            return
        if self.server.refuse:
            self.send_error(503)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'multipart/x-mixed-replace; boundary=frame')
        self.end_headers()
        try:
            while not self.server.finished.wait(.1):
                if self.server.drop:
                    return
                frame = self.server.jpeg
                self.wfile.write(b'--frame\r\nContent-Type: image/jpeg\r\nContent-Length: '
                                 + str(len(frame)).encode() + b'\r\n\r\n' + frame + b'\r\n')
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass


@unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('ffprobe'), 'FFmpeg optional dependency required')
class RecordingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jpeg = subprocess.check_output(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i',
            'testsrc=size=120x260:rate=10', '-frames:v', '1', '-f', 'image2pipe', '-c:v', 'mjpeg', 'pipe:1'])
        cls.landscape = subprocess.check_output(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i',
            'testsrc=size=260x120:rate=10', '-frames:v', '1', '-f', 'image2pipe', '-c:v', 'mjpeg', 'pipe:1'])

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.home = Path(self.temp.name)
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.daemon_threads = True
        self.server.jpeg = self.jpeg
        self.server.finished = threading.Event()
        self.server.refuse = self.server.drop = False
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.env = dict(os.environ, IOS_HARNESS_HOME=str(self.home),
            IOS_HARNESS_WDA_PORT=str(self.server.server_port), IOS_HARNESS_MJPEG_PORT=str(self.server.server_port),
            http_proxy='http://127.0.0.1:1', HTTP_PROXY='http://127.0.0.1:1', PYTHONDONTWRITEBYTECODE='1')
        self.env.pop('IOS_HARNESS_UDID', None)
        (self.home / 'run').mkdir()
        (self.home / 'state.json').write_text(json.dumps({'current_udid': PHONE, 'current_kind': 'physical',
                                                        f'tunnel_{PHONE}': '127.0.0.1'}))
        (self.home / 'run' / f'wda-session-{PHONE}.id').write_text('fixture')

    def tearDown(self):
        if (self.home / 'run' / f'record-{PHONE}.pid').exists():
            subprocess.run([str(ROOT / 'bin/ios-harness'), 'record', 'stop'], env=self.env,
                           capture_output=True, timeout=20)
        self.server.finished.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.temp.cleanup()

    def cli(self, *args, ok=True):
        proc = subprocess.run([str(ROOT / 'bin/ios-harness'), *args], env=self.env,
                              capture_output=True, text=True, timeout=25)
        data = json.loads(proc.stdout)
        self.assertEqual(proc.returncode == 0, ok, proc.stderr + proc.stdout)
        self.assertEqual(data['ok'], ok)
        return data

    def check_movie(self, path):
        info = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-show_streams', '-show_format',
                                                   '-of', 'json', path]))
        self.assertGreater(float(info['format']['duration']), 0)
        self.assertEqual(len(info['streams']), 1)
        stream = info['streams'][0]
        self.assertEqual((stream['codec_name'], stream['width'], stream['height']), ('h264', 588, 1280))
        subprocess.run(['ffmpeg', '-v', 'error', '-xerror', '-i', path, '-f', 'null', '-'],
                       check=True, capture_output=True, timeout=10)

    def test_start_stop_encodes_and_finalizes_movie(self):
        result = self.cli('record', 'start', '--name', 'quoted"name')
        self.assertEqual(result['backend'], 'wda-mjpeg')
        self.assertEqual(self.cli('record', 'start', ok=False)['error_code'], 'record_already_running')
        self.server.jpeg = self.landscape
        time.sleep(.4)
        stopped = self.cli('record', 'stop')
        self.assertFalse(stopped['audio'])
        self.check_movie(stopped['path'])
        self.assertEqual(json.loads(Path(stopped['path'] + '.json').read_text())['status'], 'complete')
        self.assertFalse((self.home / 'run' / f'record-{PHONE}.pid').exists())

    def test_archive_stops_recording_before_zip(self):
        self.cli('session', 'start', 'recording')
        started = self.cli('record', 'start')
        result = self.cli('session', 'stop')
        self.check_movie(started['path'])
        with zipfile.ZipFile(result['zip']) as archive:
            self.assertIsNone(archive.testzip())
            member = next(name for name in archive.namelist() if name.endswith('.mp4'))
            self.assertEqual(archive.read(member), Path(started['path']).read_bytes())
            self.assertEqual(json.loads(archive.read(member + '.json'))['status'], 'complete')
        self.assertFalse((self.home / 'run' / f'record-{PHONE}.pid').exists())

    def test_unavailable_stream_does_not_report_started(self):
        self.cli('session', 'start', 'unavailable')
        self.server.refuse = True
        self.assertEqual(self.cli('record', 'start', ok=False)['error_code'], 'record_start_failed')
        self.assertFalse((self.home / 'run' / f'record-{PHONE}.pid').exists())
        self.cli('session', 'stop', ok=False)

    def test_unavailable_wda_returns_json_error(self):
        self.env['IOS_HARNESS_WDA_PORT'] = '1'
        self.assertEqual(self.cli('record', 'start', ok=False)['error_code'], 'wda_unreachable')
        self.assertFalse((self.home / 'run' / f'record-{PHONE}.pid').exists())

    def test_stream_disconnect_cannot_be_archived_as_success(self):
        session = self.cli('session', 'start', 'disconnect')
        started = self.cli('record', 'start')
        self.server.drop = True
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            status = json.loads(Path(started['path'] + '.json').read_text())
            if status['status'] == 'failed':
                break
            time.sleep(.1)
        self.assertEqual(status['status'], 'failed')
        self.assertEqual(self.cli('session', 'stop', ok=False)['error_code'], 'session_archive_failed')
        self.assertFalse(Path(session['path'] + '.zip').exists())
        self.cli('record', 'stop', ok=False)
        self.cli('session', 'stop', ok=False)


class DependencyTests(unittest.TestCase):
    def test_missing_ffmpeg_has_actionable_error(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            (home / 'state.json').write_text(json.dumps({'current_udid': PHONE, 'current_kind': 'physical'}))
            env = dict(os.environ, IOS_HARNESS_HOME=folder, PATH='/usr/bin:/bin')
            env.pop('IOS_HARNESS_UDID', None)
            result = subprocess.run([str(ROOT / 'bin/ios-harness'), 'record', 'start'],
                                    env=env, text=True, capture_output=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            data = json.loads(result.stdout)
            self.assertEqual(data['error_code'], 'ffmpeg_missing')
            self.assertIn('brew install ffmpeg', data['fix'])


if __name__ == '__main__':
    unittest.main()
