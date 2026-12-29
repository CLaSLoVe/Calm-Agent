import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


class PrivateMusicBuild(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.run_dir = Path(scratch.name)
        self.bundle = self.run_dir / 'candidate.app'
        self.resources = self.bundle / 'Contents/Resources'
        self.resources.mkdir(parents=True)
        self.source = self.run_dir / 'jamendo-client-id'
        self.source.write_bytes(b'Fixture42\n')
        self.dest = self.resources / 'JamendoClientID.txt'

    def stage(self, identity='app.orvlet.desktop.experiment', opt_in='1', **kwargs):
        info = dict(CFBundleIdentifier=identity, **kwargs)
        (self.bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
        script = Path(__file__).resolve().parents[1] / 'scripts/experiment_jamendo.py'
        result = subprocess.run([sys.executable, script, self.bundle], capture_output=True,
                                env=dict(os.environ, ORVLET_RUN_DIR=str(self.run_dir),
                                         FERRILA_INCLUDE_JAMENDO_CLIENT=opt_in))
        self.assertNotIn(b'Fixture42', result.stdout + result.stderr)
        return result.returncode

    def test_explicit_private_build(self):
        self.assertEqual(self.stage(), 0)
        self.assertEqual(self.dest.read_bytes(), b'Fixture42')
        self.assertEqual(self.dest.stat().st_mode & 0o077, 0)

    def test_other_editions_and_public_updater(self):
        for options in [dict(identity='app.orvlet.desktop'), dict(opt_in='0'), dict(SUFeedURL='feed')]:
            with self.subTest(options=options):
                self.assertNotEqual(self.stage(**options), 0)
                self.assertFalse(self.dest.exists())

    def test_invalid_or_redirected_input(self):
        for raw in [b'', b'invalid&id', b'A' * 65, b'first\nsecond']:
            self.source.write_bytes(raw)
            self.assertNotEqual(self.stage(), 0)
            self.assertFalse(self.dest.exists())
        other = self.run_dir / 'private'
        self.source.rename(other)
        other.write_bytes(b'Fixture42')
        self.source.symlink_to(other)
        self.assertNotEqual(self.stage(), 0)
        self.assertFalse(self.dest.exists())

    def test_does_not_replace_an_existing_file(self):
        self.dest.write_bytes(b'unrelated')
        self.assertNotEqual(self.stage(), 0)
        self.assertEqual(self.dest.read_bytes(), b'unrelated')


if __name__ == '__main__':
    unittest.main()
