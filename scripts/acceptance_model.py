"""Refuse a pre-policy Debug executable before it can send a paid request."""
import mmap
from pathlib import Path

MARKER = b'orvlet-test-transport-sol-standard-v1'

def require_standard_transport(executable):
    executable = Path(executable).resolve()
    dylib = executable.with_name(executable.name + '.debug.dylib')
    image = dylib if dylib.is_file() else executable
    if image.is_file() and image.stat().st_size:
        with image.open('rb') as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
            if data.find(MARKER) >= 0:
                return
    raise SystemExit(f'No model request sent. Rebuild {executable} with the Sol Standard test transport.')
