"""Install a client ID from the private build directory before signing."""
import os
from pathlib import Path
import plistlib
import sys


def stage(bundle: Path, run: Path) -> None:
    if os.environ.get('FERRILA_INCLUDE_JAMENDO_CLIENT') != '1' or not bundle.resolve().is_relative_to(run.resolve()):
        sys.exit('Only an explicitly requested local build can include a Jamendo client.')
    with (bundle / 'Contents/Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    if info.get('CFBundleIdentifier') != 'app.orvlet.desktop.experiment' or 'SUFeedURL' in info:
        sys.exit('Refusing to include the Jamendo client in a distributable app.')
    source = run / 'jamendo-client-id'
    if not source.is_file() or source.is_symlink() or source.stat().st_size > 66:
        sys.exit('Missing or invalid private Jamendo client ID file.')
    client = source.read_bytes().strip()
    if not 4 <= len(client) <= 64 or not client.isalnum():
        sys.exit('Invalid Jamendo client ID.')
    destination = bundle / 'Contents/Resources/JamendoClientID.txt'
    if not destination.parent.resolve().is_relative_to(bundle.resolve()):
        sys.exit('Unexpected resource directory.')
    with os.fdopen(os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as stream:
        stream.write(client)


if __name__ == '__main__':
    stage(Path(sys.argv[1]), Path(os.environ['ORVLET_RUN_DIR']))
