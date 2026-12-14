"""Install only verified, relocatable interpreter components in the WebKit app."""
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / '.local/runtime-cache'
VERSION = '3.13.18'
RELEASE = '20261208'
LOCK = {
    'arm64': '84822e190b61355cb221ae0f376a29e386f0017e908876914c6bc0a15886b45a',
    'x86_64': '6680a3d717b40d522eb4b5bc3ee564b12d78e1b9dfb4a04630d8f158640aa1d0',
}


def install(resources, arch, identity):
    cpu = 'aarch64' if arch == 'arm64' else arch
    name = f'cpython-{VERSION}+{RELEASE}-{cpu}-apple-darwin-install_only_stripped.tar.gz'
    url = f'https://github.com/astral-sh/python-build-standalone/releases/download/{RELEASE}/{name}'
    CACHE.mkdir(parents=True, exist_ok=True)
    archive = CACHE / name
    if not archive.exists():
        with tempfile.NamedTemporaryFile(dir=CACHE, delete=False) as tmp:
            try:
                subprocess.run(['curl','--proto','=https','--proto-redir','=https','-fsSL','--max-time','180',url,'-o',tmp.name],check=True)
                if hashlib.sha256(Path(tmp.name).read_bytes()).hexdigest() != LOCK[arch]:
                    raise ValueError('Python download did not match the pinned release')
                os.replace(tmp.name, archive)
            finally:
                Path(tmp.name).unlink(missing_ok=True)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != LOCK[arch]:
        raise ValueError(f'Incorrect digest for {archive}')
    dest = resources / 'Python' / arch
    if (all((dest / path).is_file() for path in ('version', 'bin/python3.13', 'lib/libpython3.13.dylib', 'lib/python3.13/os.py'))
            and (dest / 'version').read_text() == LOCK[arch] + identity):
        return
    dest.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive) as package:
        for item in package:
            if not item.isfile() or not item.name.startswith('python/') or '..' in Path(item.name).parts:
                continue
            rel = item.name[7:]
            if rel not in ('bin/python3.13','lib/libpython3.13.dylib'):
                if not rel.startswith('lib/python3.13/') or '/site-packages/' in rel or '/__pycache__/' in rel:
                    continue
                if rel.endswith(('.pyc','.a')) or '/_tkinter.' in rel: continue
            path = dest / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open('wb') as f:
                shutil.copyfileobj(package.extractfile(item), f)
            if rel.startswith('bin/') or rel.endswith(('.so','.dylib')):
                path.chmod(0o755)
                subprocess.run(['codesign','-f','-s',identity,str(path)],check=True,stderr=subprocess.PIPE)
    (dest / 'version').write_text(LOCK[arch] + identity)
    assert (dest/'bin/python3.13').is_file() and (dest/'lib/libpython3.13.dylib').is_file()


if __name__ == '__main__':
    app, config, identity = sys.argv[1:]
    for architecture in ([platform.machine()] if config == 'Debug' else LOCK):
        install(Path(app)/'Contents/Resources', architecture, identity)
