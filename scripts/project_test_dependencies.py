"""Public test-only wheels. Nothing here is bundled in the app or available to user projects."""
import hashlib
from pathlib import Path
import platform
import subprocess
import tempfile

MANIFEST = {
    'arm64': ('f9/0e/37d7d3eca6c879fbd9dba21268427dffda1ab00d4eb05b32923d4fbe3b12/pillow-11.3.0-cp313-cp313-macosx_11_0_arm64.whl',
              '7db51d222548ccfd274e4572fdbf3e810a5e66b00608862f947b163e613b67dd'),
    'x86_64': ('01/f4/91d5b3ffa718df2f53b0dc109877993e511f4fd055d7e9508682e8aba092/pillow-11.3.0-cp313-cp313-macosx_10_13_x86_64.whl',
               'ec1ee50470b0d050984394423d96325b744d55c701a439d2bd66089bff963d3c'),
}


def prepare(root):
    suffix, digest = MANIFEST[platform.machine()]
    path = root / '.local/runtime-cache' / Path(suffix).name
    path.parent.mkdir(exist_ok=True, parents=True)
    if not path.exists():
        with tempfile.TemporaryDirectory(dir=path.parent) as folder:
            temp = Path(folder) / path.name
            subprocess.run(['curl','-fsS','--max-time','90','https://files.pythonhosted.org/packages/'+suffix,'-o',temp],check=True)
            if hashlib.sha256(temp.read_bytes()).hexdigest() != digest:
                raise ValueError('Wrong test wheel hash')
            temp.replace(path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError('Damaged test fixture')
