"""Image artifact and failure regressions using a generated PNG, no devices."""
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[1]


def png(width, height):
    def chunk(kind, data):
        return struct.pack('!I', len(data)) + kind + data + struct.pack('!I', zlib.crc32(kind + data))
    rows = b''.join(b'\x00' + bytes([y % 256, 80, 150]) * width for y in range(height))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('!2I5B', width, height, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(rows)) + chunk(b'IEND', b'')


@unittest.skipUnless(sys.platform == 'darwin', 'sips requires macOS')
class ScreenshotTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.folder = Path(self.temp.name)
        self.source = self.folder / 'original.png'
        self.source.write_bytes(png(120, 240))
        Path(str(self.source) + '.json').write_text(json.dumps({'logical_size': [40, 80], 'original_size': [120, 240], 'origin': [0, 0]}))
        self.env = dict(os.environ, IOS_HARNESS_HOME=str(self.folder / 'home'))
        self.env.pop('IOS_HARNESS_UDID', None)

    def tearDown(self):
        self.temp.cleanup()

    def capture(self, *args, ok=True):
        proc = subprocess.run([str(ROOT / 'bin/ios-harness'), 'screenshot', '--from', str(self.source), *args], env=self.env, text=True, capture_output=True, timeout=10)
        data = json.loads(proc.stdout)
        self.assertEqual(proc.returncode == 0, ok, proc.stderr + proc.stdout)
        self.assertEqual(data['ok'], ok)
        return data

    def test_crop_mapping_and_unique_names(self):
        first = self.capture('--crop', '30,60,60,90', '--preview-max', '45', '--name', 'same')
        second = self.capture('--crop', '30,60,60,90', '--preview-max', '45', '--name', 'same')
        self.assertEqual(first['size'], [60, 90])
        self.assertEqual(first['preview_size'], [30, 45])
        self.assertEqual(first['origin_points'], [10, 20])
        self.assertEqual(first['preview_to_points'], [2/3, 2/3])
        self.assertNotEqual(first['path'], second['path'])
        self.assertEqual(self.source.read_bytes(), png(120, 240))

    def test_invalid_crop_publishes_no_image(self):
        self.capture('--crop', '100,200,60,90', ok=False)
        self.assertEqual(list((self.folder / 'home/screenshots').glob('*.png')), [])

    def test_inline_budget_and_full_only(self):
        result = self.capture('--inline', '--inline-max', '20')
        self.assertTrue(result['inline_dropped'])
        self.assertNotIn('image_base64', result)
        full = self.capture('--no-small')
        self.assertIsNone(full['path_small'])
        self.assertEqual(full['path'], full['preview_path'])

    def test_corrupt_image_is_an_error(self):
        self.source.write_bytes(b'')
        self.capture(ok=False)
        self.assertEqual(list((self.folder / 'home/screenshots').glob('*.png')), [])


if __name__ == '__main__':
    unittest.main()
