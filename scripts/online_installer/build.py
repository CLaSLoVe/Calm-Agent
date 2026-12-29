"""Make a small online DMG from the existing signed native release, without resigning it."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import sys
from urllib.parse import quote

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE.parent))
from build_workspace import acquire_build_slot, use_workspace
from release_signing import release_identity

APP = ROOT / 'dist/Ferrila.app'
FRAMEWORK = Path('Contents/Frameworks/Chromium Embedded Framework.framework')
BINARY = 'Chromium Embedded Framework'


def run(*args):
    subprocess.run(args, check=True)


def sha(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def files(root):
    result = {}
    for f in root.rglob('*'):
        if f.is_symlink() or f.name in ('manifest.json', 'extensions.json', 'Extensions', 'ChromiumExtensions') or f.suffix == '.crx':
            raise ValueError(f'Unexpected bundle entry: {f.name}')
        if f.is_file():
            result[str(f.relative_to(root))] = sha(f)
    return result


def main():
    acquire_build_slot()
    work = Path(os.environ['ORVLET_RUN_DIR'])
    run('codesign', '--verify', '--deep', '--strict', APP)
    info = plistlib.loads((APP / 'Contents/Info.plist').read_bytes())
    version = info['CFBundleShortVersionString']
    distributions = runpy.run_path(str(HERE.parent / 'build-native-chromium.py'))['DISTRIBUTIONS']
    dist = distributions[sys.argv[1]]
    archive = ROOT / '.local/cef' / (dist.directory + dist.archive_suffix)
    if sha(archive) != dist.sha256:
        raise ValueError('Unexpected CEF archive')
    member = dist.directory + '/Release/' + FRAMEWORK.name
    run('/usr/bin/tar', '-xf', archive, '-C', work, member)
    upstream = work / member
    payload = work / 'payload'
    payload.mkdir()
    shutil.copytree(APP, payload / APP.name, ignore=lambda d, _: [FRAMEWORK.name] if Path(d) == (APP / FRAMEWORK).parent else [])
    run('python3', HERE.parent / 'credential_check.py', '--bundle', payload / APP.name)
    signed = APP / FRAMEWORK
    # Preserve the release's original Mach-O header and signature. The intervening
    # executable bytes and resources must be identical to the pinned upstream build.
    original = (upstream / BINARY).read_bytes()
    final = (signed / BINARY).read_bytes()
    header = 16384
    # Find the first different block after the header, including a changed signature.
    end = next((n for n in range(header, len(final), 16384)
                if original[n:n+16384] != final[n:n+16384]), len(final))
    if len(final) - end > 4 * 1024 * 1024:
        raise ValueError('Wrong Chromium distribution for this release')
    (payload / 'header').write_bytes(final[:header])
    (payload / 'signature').write_bytes(final[end:])
    shutil.copytree(signed / '_CodeSignature', payload / '_CodeSignature')
    (payload / 'files.json').write_text(json.dumps(files(APP), sort_keys=True))
    image = work / 'image'
    installer = image / 'Install Ferrila.app'
    resources = installer / 'Contents/Resources'
    executable = installer / 'Contents/MacOS/Installer'
    resources.mkdir(parents=True)
    executable.parent.mkdir()
    shutil.copyfile(APP / 'Contents/Resources/AppIcon.icns', resources / 'AppIcon.icns')
    package = resources / 'Ferrila.tar'
    run('/usr/bin/tar', '--no-mac-metadata', '-cf', package, '-C', payload, '.')
    meta = dict(CFBundleName='Install Ferrila', CFBundleIdentifier='app.orvlet.installer',
                CFBundleExecutable='Installer', CFBundlePackageType='APPL', CFBundleIconFile='AppIcon',
                CFBundleVersion=info['CFBundleVersion'], CFBundleShortVersionString=version,
                LSMinimumSystemVersion='14.0', NSHighResolutionCapable=True)
    (installer / 'Contents/Info.plist').write_bytes(plistlib.dumps(meta))
    generated = work / 'Release.swift'
    generated.write_text(f'''enum Release {{
    static let url = "{dist.base_url + quote(archive.name)}"
    static let bytes: Int64 = {archive.stat().st_size}
    static let archiveHash = "{dist.sha256}"
    static let packageHash = "{sha(package)}"
    static let member = "{member}"
    static let signatureOffset: UInt64 = {end}
    static let version = "{version}"
}}
''')
    run('xcrun', 'swiftc', '-j4', '-Osize', '-target', 'arm64-apple-macos14.0', HERE / 'main.swift',
        generated, '-o', executable)
    run('codesign', '--sign', release_identity(), '--force', installer)
    run('codesign', '--verify', '--strict', '--deep', installer)
    dmg = work / f'Ferrila-{version}-macOS-arm64-Online.dmg'
    run('hdiutil', 'create', '-quiet', '-volname', 'Install Ferrila', '-fs', 'HFS+', '-format', 'ULMO',
        '-nospotlight', '-srcfolder', image, dmg)
    run('hdiutil', 'verify', '-quiet', dmg)
    mount = work / 'mount'
    mount.mkdir()
    run('hdiutil', 'attach', '-quiet', '-nobrowse', '-noautoopen', '-readonly', '-mountpoint', mount, dmg)
    try:
        mounted = mount / installer.name
        run('codesign', '--verify', '--strict', '--deep', mounted)
        check = work / 'check'
        check.mkdir()
        run(mounted / 'Contents/MacOS/Installer', '--verify-install', check)
        run('diff', '-qr', APP, check / APP.name)
        run('codesign', '--verify', '--strict', '--deep', '--verbose=2', check / APP.name)
        preview = 'online-installer.png' if APP.parent == ROOT / 'dist' else f'online-installer-{APP.parent.name}.png'
        shutil.copyfile(check / 'installer.png', ROOT / '.local' / preview)
    finally:
        run('hdiutil', 'detach', '-quiet', mount)
    print(dmg.name, dmg.stat().st_size, sha(dmg))
    dmg.replace(APP.parent / dmg.name)


if __name__ == '__main__':
    use_workspace()
    if len(sys.argv) == 3:
        APP = Path(sys.argv[2]).resolve(strict=True)
        if APP.name != 'Ferrila.app' or not APP.is_relative_to(ROOT / 'dist'):
            raise ValueError('Select a signed Ferrila.app under dist')
    main()
