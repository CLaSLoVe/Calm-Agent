"""Select one release identity for all macOS variants sharing Ferrila's bundle ID."""
import os
from pathlib import Path
import re
import subprocess

PIN = Path(__file__).resolve().parents[1] / '.local/release-signing.sha1'


def release_identity():
    override = os.environ.get('ORVLET_SIGNING_IDENTITY')
    if override:
        return override
    if PIN.exists():
        fingerprint = PIN.read_text().strip()
        if not re.fullmatch(r'[0-9a-fA-F]{40}', fingerprint):
            raise ValueError(f'Expected a signing certificate SHA-1 fingerprint in {PIN}')
        # Let codesign fail if the private key is missing. Falling back would
        # silently change the app identity used by macOS privacy settings.
        return fingerprint
    listing = subprocess.check_output(['/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning'], text=True)
    matches = re.findall(r'^\s*\d+\) ([A-Fa-f0-9]{40}) "(?:Apple Development|Developer ID Application):', listing, re.M)
    return matches[0] if len(matches) == 1 else '-'


if __name__ == '__main__':
    print(release_identity())
