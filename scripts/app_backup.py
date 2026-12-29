#!/usr/bin/env python3
"""Back up a local Ferrila app, keeping two completed backups per edition."""
import argparse
import datetime
import fcntl
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from build_workspace import RUN_ENV, use_workspace


def is_orvlet(bundle, *, experiment=False):
    if bundle.is_symlink() or not bundle.is_dir():
        return False
    try:
        with (bundle / 'Contents/Info.plist').open('rb') as stream:
            expected = 'app.orvlet.desktop.experiment' if experiment else 'app.orvlet.desktop'
            return plistlib.load(stream).get('CFBundleIdentifier') == expected
    except (FileNotFoundError, plistlib.InvalidFileException):
        return False


def rotate(root, source=None, *, experiment=False):
    folder = root / '.local' / ('experiment-backups' if experiment else 'build-backups')
    if folder.resolve() != folder:
        raise ValueError('Backup directory must be inside the project')
    folder.mkdir(parents=True, exist_ok=True)
    lock = os.open(folder, os.O_RDONLY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if source is not None:
            if not is_orvlet(source, experiment=experiment) or source.resolve().is_relative_to(folder):
                raise ValueError('Expected a Ferrila application outside the backup directory')
            stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S%f')
            prefix = 'Ferrila-实验版' if experiment else 'Ferrila-backup'
            target = folder / f'{prefix}-{stamp}.app'
            with tempfile.TemporaryDirectory(prefix='.staging-', dir=os.environ.get(RUN_ENV, folder)) as temporary:
                staged = Path(temporary) / 'Ferrila.app'
                subprocess.run(['ditto', source, staged], check=True)
                subprocess.run(['codesign', '--verify', '--deep', '--strict', staged], check=True)
                staged.rename(target)

        backups = []
        pattern = r'Ferrila-实验版-(?:\d+-)?' if experiment else r'(?:Ferrila|Orvlet)-.*?'
        for bundle in folder.iterdir():
            match = re.fullmatch(pattern + r'(\d{8}-\d{6})(\d{1,6})?\.app', bundle.name)
            if match and is_orvlet(bundle, experiment=experiment):
                stamp = match[1] + (match[2] or '').ljust(6, '0')
                backups.append((stamp, bundle))
        for _, old in sorted(backups, reverse=True)[2:]:
            shutil.rmtree(old)
    finally:
        os.close(lock)


if __name__ == '__main__':
    use_workspace()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--experiment', action='store_true', help='Use the separate private experiment backup folder')
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument('--prune', action='store_true', help='Rotate existing backups only')
    action.add_argument('app', nargs='?', type=Path, help='Application bundle to back up')
    args = parser.parse_args()
    rotate(Path(__file__).resolve().parents[1], args.app, experiment=args.experiment)
