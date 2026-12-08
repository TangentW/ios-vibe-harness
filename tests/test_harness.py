"""Regression tests for matching, transport, CLI targeting and artifacts (stdlib)."""
import argparse
import http.server
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'python'))
from parse_source import parse_source
from wda_request import request, WDAError
from devices import physical_device
from session_archive import archive
import ui

SIM = '11111111-1111-1111-1111-111111111111'
OTHER = '22222222-2222-2222-2222-222222222222'


def element(label='Cancel', y=100, **attrs):
    values = dict(label=label, name=label, x=10, y=y, width=120, height=44, visible='true', enabled='true', **attrs)
    return '<XCUIElementTypeButton ' + ' '.join(f'{k}="{v}"' for k, v in values.items()) + '/>'


def source(*children):
    return '<XCUIElementTypeApplication x="0" y="0" width="402" height="874">' + ''.join(children) + '</XCUIElementTypeApplication>'


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    def __init__(self):
        super().__init__(('127.0.0.1', 0), Handler)
        self.calls = []
        self.source = source(element())
        self.fail = None
        self.thread = threading.Thread(target=self.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.shutdown()
        self.server_close()
        self.thread.join()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.respond('GET')

    def do_POST(self):
        self.respond('POST')

    def respond(self, method):
        length = int(self.headers.get('Content-Length', 0))
        body = json.loads(self.rfile.read(length)) if length else None
        self.server.calls.append((method, self.path, body))
        if self.server.fail == 'lost' and self.path.endswith('/actions') or self.server.fail == 'lost_app' and '/wda/apps/' in self.path:
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        status = 200
        value = {}
        if self.path.endswith('/source'):
            value = self.server.source
        elif self.path.endswith('/status'):
            value = {'ready': True}
        elif self.path.endswith('/size'):
            value = {'width': 402, 'height': 874}
        elif self.path.endswith('/active'):
            value = {'ELEMENT': 'focused'}
        if self.path.startswith('/session/stale/'):
            status, value = 404, {'error': 'invalid session id'}
        if self.server.fail == '500':
            status, value = 500, {'error': 'internal error'}
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        result = {'value': value}
        if self.path == '/session':
            result = {'value': {'sessionId': 'fresh'}}
        self.wfile.write(json.dumps(result).encode())


class HarnessTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.home = Path(self.temp.name)
        self.server = Server()
        self.base = f'http://127.0.0.1:{self.server.server_port}'
        self.sid = self.home / 'session'
        self.sid.write_text('fresh')
        self.env = dict(os.environ, IOS_HARNESS_HOME=str(self.home), IOS_HARNESS_WDA_PORT=str(self.server.server_port), PYTHONDONTWRITEBYTECODE='1')
        self.env.pop('IOS_HARNESS_UDID', None)
        (self.home / 'state.json').write_text(json.dumps({'current_udid': SIM, 'current_kind': 'simulator'}))
        (self.home / 'run').mkdir()
        (self.home / 'run' / f'session-{SIM}.txt').write_text('fresh')

    def tearDown(self):
        self.server.close()
        self.temp.cleanup()

    def cli(self, *args, ok=True):
        proc = subprocess.run([str(ROOT / 'bin/ios-harness'), *args], env=self.env, text=True, capture_output=True, timeout=12)
        self.assertEqual(proc.returncode == 0, ok, proc.stderr + proc.stdout)
        data = json.loads(proc.stdout)
        self.assertEqual(data['ok'], ok)
        return data

    def run_ui(self, command, **changes):
        args = argparse.Namespace(base=self.base, session_file=str(self.sid), command=command, timeout=1,
             query=[], text=None, identifier=None, region='full', exact=False, nested=False,
             include_unlabeled=False, verbose=False, limit=30, alerts_only=False, at=None, wait=None)
        for k, v in changes.items():
            setattr(args, k, v)
        return ui.run(args)

    def test_no_match_never_taps(self):
        data = self.cli('tap-on', 'Continue', ok=False)
        self.assertEqual(data['error_code'], 'element_not_found')
        self.assertFalse(any(path.endswith('/actions') for _, path, _ in self.server.calls))

    def test_batch_queries_share_snapshot(self):
        self.server.source = source(element('登录'), element('取消', 200))
        data = self.cli('scan', '--query', '登录', '--query', '取消')
        self.assertTrue(data['matched'])
        self.assertEqual(sum(p.endswith('/source') for _, p, _ in self.server.calls), 1)
        self.assertFalse(any(p.endswith('/status') for _, p, _ in self.server.calls))

    def test_distinct_equal_labels_are_ambiguous(self):
        self.server.source = source(element('Edit'), element('Edit', 200))
        self.assertEqual(self.cli('tap-on', 'Edit', ok=False)['error_code'], 'element_ambiguous')
        self.assertEqual(len(parse_source(self.server.source)['elements']), 2)

    def test_exact_and_identifier(self):
        self.server.source = source(element('Cancel'), '<XCUIElementTypeButton label="Continue later" name="continue_id" x="10" y="200" width="120" height="44" enabled="true"/>')
        self.assertFalse(self.cli('scan', '--query', 'Continue', '--exact')['matched'])
        self.assertEqual(self.cli('tap-on', '--identifier', 'continue_id')['y'], 222)

    def test_offscreen_and_disabled_never_tap(self):
        self.server.source = source(element('Next', 1000), element('Next', 200).replace('enabled="true"', 'enabled="false"'))
        self.cli('tap-on', 'Next', ok=False)
        self.assertFalse(any(p.endswith('/actions') for _, p, _ in self.server.calls))

    def test_wait_then_tap(self):
        def reveal():
            time.sleep(.15)
            self.server.source = source(element('Next'))
        thread = threading.Thread(target=reveal)
        thread.start()
        self.assertTrue(self.cli('tap-on', 'Next', '--wait', '2s')['ok'])
        thread.join()
        self.assertEqual(sum(p.endswith('/actions') for _, p, _ in self.server.calls), 1)

    def test_invalid_source_is_not_stable(self):
        self.server.source = 'not XML'
        self.assertEqual(self.cli('wait-for-stable', ok=False)['error_code'], 'source_parse')

    def test_stability_compares_beyond_limit(self):
        original = ui.parse_source
        snapshots = []
        def observe(*args, **kwargs):
            snapshots.append(kwargs['max_elements'])
            return original(*args, **kwargs)
        with patch.object(ui, 'parse_source', side_effect=observe):
            self.assertTrue(self.run_ui('wait-for-stable')['stable'])
        self.assertEqual(snapshots, [0, 0])

    def test_wait_deadline(self):
        start = time.monotonic()
        self.cli('wait-for', 'Missing', '--timeout', '0.3s', ok=False)
        self.assertLess(time.monotonic() - start, 1.5)

    def test_lost_action_response_is_not_repeated(self):
        self.server.fail = 'lost'
        with self.assertRaises(WDAError) as raised:
            request(self.base, 'POST', '/session/fresh/actions', {}, retry=3)
        self.assertEqual(raised.exception.payload['error_code'], 'action_result_unknown')
        self.assertEqual(len(self.server.calls), 1)

    def test_launch_does_not_replay_lost_action(self):
        state = json.loads((self.home / 'state.json').read_text())
        state['tunnel_phone'] = '127.0.0.1'
        (self.home / 'state.json').write_text(json.dumps(state))
        (self.home / 'run' / 'wda-session-phone.id').write_text('fresh')
        self.server.fail = 'lost_app'
        data = self.cli('launch', 'example.test', '--udid', 'phone', ok=False)
        self.assertEqual(data['error_code'], 'action_result_unknown')
        self.assertEqual(len(self.server.calls), 1)

    def test_get_retries_and_preserves_error(self):
        self.server.fail = '500'
        with self.assertRaises(WDAError):
            request(self.base, 'GET', '/status', retry=2)
        self.assertEqual(len(self.server.calls), 2)

    def test_stale_session_recovers_once(self):
        self.sid.write_text('stale')
        data = request(self.base, 'GET', '/session/{session}/window/size', session_file=str(self.sid), ensure_session=True, retry=1)
        self.assertEqual(data['value']['width'], 402)
        self.assertEqual(self.sid.read_text(), 'fresh')
        self.assertEqual(len(self.server.calls), 3)

    def test_clear_uses_focused_element(self):
        self.assertTrue(self.run_ui('clear-text')['ok'])
        self.assertEqual([p for _, p, _ in self.server.calls], ['/session/fresh/element/active', '/session/fresh/element/focused/clear'])

    def test_type_does_not_echo_secret(self):
        data = self.cli('type', 'private-test-password')
        self.assertNotIn('private-test-password', json.dumps(data))
        self.assertEqual(data['length'], 21)

    def test_explicit_target_apps(self):
        fake = self.home / 'bin'
        fake.mkdir()
        script = fake / 'xcrun'
        script.write_text('#!/bin/sh\nprintf \'%s\\n\' "$*" > "$IOS_HARNESS_HOME/args"\nprintf \'{}\\n\'\n')
        script.chmod(0o755)
        self.env['PATH'] = str(fake) + ':' + self.env['PATH']
        self.cli('apps', '--udid', OTHER)
        self.assertIn(OTHER, (self.home / 'args').read_text())
        self.assertNotIn(SIM, (self.home / 'args').read_text())

    def test_setup_reuses_session(self):
        self.cli('setup', '--udid', SIM)
        self.server.calls.clear()
        self.assertEqual(self.cli('setup', '--udid', SIM)['status'], 'already_running')
        self.assertFalse(any(p == '/session' for _, p, _ in self.server.calls))

    def test_popup_scope_and_deny(self):
        xml = source(element('Allow'), '<XCUIElementTypeAlert label="Would like to send you notifications" x="0" y="0" width="400" height="500">' + element('Allow', 250) + '</XCUIElementTypeAlert>')
        data = parse_source(xml, alerts_only=True, nested=True)
        self.assertEqual(sum(e.get('label') == 'Allow' for e in data['elements']), 1)
        proc = subprocess.run([sys.executable, str(ROOT / 'python/popup_match.py'), '--rules', str(ROOT / 'data/popup_rules.json'), '--policy', 'deny'], input=json.dumps(data), text=True, capture_output=True)
        self.assertFalse(json.loads(proc.stdout)['found'])

    def test_device_new_schema_and_simulator_filter(self):
        device = {'properties': {'hardware': {'udid': 'phone', 'platform': 'iOS', 'reality': 'physical'}, 'connection': {'state': 'connected', 'transportType': 'wired'}, 'state': {'developerModeStatus': {'enabled': {'mode': 1}}}}}
        self.assertTrue(physical_device(device)['developer_mode'])
        device['properties']['hardware']['reality'] = 'simulated'
        self.assertIsNone(physical_device(device))

    def test_archive_contains_finished_artifacts(self):
        folder = self.home / 'session-dir'
        folder.mkdir()
        (folder / 'example.log').write_text('complete')
        result = archive(folder, self.home / 'run')
        with zipfile.ZipFile(result['zip']) as zipped:
            self.assertIsNone(zipped.testzip())
            self.assertEqual(zipped.read('session-dir/example.log'), b'complete')


if __name__ == '__main__':
    unittest.main()
