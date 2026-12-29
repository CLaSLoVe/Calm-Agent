"""Exercise workspace ownership using real short-lived build processes."""
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


class BuildWorkspaceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        scripts = self.root / 'scripts'
        scripts.mkdir()
        self.tool = scripts / 'build_workspace.py'
        shutil.copy2(ROOT / 'scripts' / self.tool.name, self.tool)
        self.pool = self.root / '.local/build-runs'

    def launch(self, code):
        return subprocess.Popen([sys.executable, str(self.tool), sys.executable, '-c', code],
                                cwd=self.root)

    def wait_for_file(self, path):
        for _ in range(250):
            if path.is_file():
                return
            time.sleep(.02)
        self.fail(f'Worker did not create {path.name}')

    def test_experiment_rotates_its_own_completed_backups_only(self):
        tool = self.tool.with_name('app_backup.py')
        shutil.copy2(ROOT / 'scripts' / tool.name, tool)
        experiments = self.root / '.local/experiment-backups'
        standard = self.root / '.local/build-backups'
        app = 'app.orvlet.desktop'

        def bundle(folder, name, identifier):
            path = folder / name
            (path / 'Contents').mkdir(parents=True)
            (path / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': identifier}))
            return path

        old, middle, latest = [bundle(experiments, f'Ferrila-实验版-{i}-20261209-01020{i}.app', app + '.experiment')
                               for i in (1, 2, 3)]
        other = bundle(experiments, 'Ferrila-实验版-4-20261209-010204.app', app)
        original = bundle(standard, 'Ferrila-backup-20261209-010200.app', app)
        external = bundle(self.root, 'Test.app', app + '.experiment')
        link = experiments / 'Ferrila-实验版-0-20261209-010200.app'
        link.symlink_to(external, target_is_directory=True)
        for _ in range(2):
            subprocess.run([sys.executable, tool, '--experiment', '--prune'], cwd=self.root, check=True)
        self.assertFalse(old.exists())
        self.assertTrue(all(p.exists() for p in (middle, latest, other, original, external, link)))

    def test_build_slot_queues_other_workspaces_and_allows_nested_build(self):
        setup = ("import sys,time,pathlib; sys.path.insert(0,'scripts'); import build_workspace as w; "
                 "w.user_temp_dir = pathlib.Path.cwd; ")
        first = self.launch(setup + "w.acquire_build_slot(); w.acquire_build_slot(); "
                            "pathlib.Path('holding').touch(); time.sleep(30)")
        self.addCleanup(self.stop_worker, first)
        self.wait_for_file(self.root / 'holding')
        second = self.launch(setup + "pathlib.Path('waiting').touch(); w.acquire_build_slot(); "
                             "pathlib.Path('entered').touch()")
        self.addCleanup(self.stop_worker, second)
        self.wait_for_file(self.root / 'waiting')
        with self.assertRaises(subprocess.TimeoutExpired):
            second.wait(timeout=.25)
        self.assertFalse((self.root / 'entered').exists())
        self.stop_worker(first)
        self.assertEqual(second.wait(timeout=10), 0)
        self.assertTrue((self.root / 'entered').exists())

    def stop_worker(self, job):
        if job.poll() is None:
            job.terminate()
            job.wait(timeout=10)

    def test_success_failure_and_active_neighbor(self):
        holding = self.launch("import os,time,pathlib; "
                              "pathlib.Path('holding').write_text(os.environ['TMPDIR']); time.sleep(30)")
        try:
            self.wait_for_file(self.root / 'holding')
            active = Path((self.root / 'holding').read_text())
            for status in (0, 7):
                job = self.launch("import tempfile,sys,pathlib; pathlib.Path(tempfile.gettempdir(), 'object').touch(); "
                                  f"sys.exit({status})")
                self.assertEqual(job.wait(timeout=10), status)
                self.assertEqual(list(self.pool.iterdir()), [active])
        finally:
            holding.terminate()
            holding.wait(timeout=10)
        self.assertEqual(list(self.pool.iterdir()), [])

    def test_crash_recovery_waits_for_surviving_worker(self):
        if sys.platform == 'darwin':
            setup = ("import sys; sys.path.insert(0,'scripts'); from build_workspace import native_check_profile; "
                     "ctx=native_check_profile(); profile=ctx.__enter__(); pathlib.Path('profile').write_text(profile); ")
        else:
            setup = ""
        job = self.launch("import os,time,pathlib; " + setup +
                          "pathlib.Path('worker').write_text(str(os.getpid())); time.sleep(30)")
        try:
            self.wait_for_file(self.root / 'worker')
            group = int((self.root / 'worker').read_text())
            if (self.root / 'profile').exists():
                self.addCleanup(shutil.rmtree, (self.root / 'profile').read_text(), True)
            job.kill()
            job.wait(timeout=10)
            self.assertEqual(self.launch('pass').wait(timeout=10), 0)
            self.assertEqual(len(list(self.pool.iterdir())), 1)
        finally:
            if (self.root / 'worker').exists():
                os.kill(int((self.root / 'worker').read_text()), signal.SIGKILL)
            if job.poll() is None:
                job.terminate()
                job.wait(timeout=10)
        for _ in range(100):
            try:
                os.killpg(group, 0)
            except ProcessLookupError:
                break
            except PermissionError:
                # macOS can report EPERM while launchd reaps an orphan.
                pass
            time.sleep(.02)
        foreign = self.pool / 'caller-supplied'
        foreign.mkdir()
        self.assertEqual(self.launch('pass').wait(timeout=10), 0)
        self.assertEqual(list(self.pool.iterdir()), [foreign])
        if (self.root / 'profile').exists():
            self.assertFalse(Path((self.root / 'profile').read_text()).exists())

    @unittest.skipUnless(sys.platform == 'darwin', 'macOS bundle exchange')
    def test_replacing_debug_product_retires_only_previous_bundle(self):
        destination = self.root / '.build/Build/Products/Debug/Orvlet.app'
        for version in ('first', 'second'):
            source = self.root / version / 'Orvlet.app'
            executable = source / 'Contents/MacOS/Orvlet'
            executable.parent.mkdir(parents=True)
            executable.write_text(version)
            subprocess.run([sys.executable, str(self.tool), '--keep-debug', str(source), str(destination)],
                           check=True)
            self.assertEqual((destination / 'Contents/MacOS/Orvlet').read_text(), version)
            if version == 'second':
                self.assertEqual(executable.read_text(), 'first')
