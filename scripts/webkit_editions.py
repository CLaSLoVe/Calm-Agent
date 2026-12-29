"""Keep private integrations out of standard WebKit and edition switches out of shared behavior."""
from pathlib import Path
import argparse
import plistlib
import re

import webkit_updates

ROOT = Path(__file__).resolve().parents[1]
STANDARD = 'app.orvlet.desktop'
EXPERIMENT = STANDARD + '.experiment'
PRIVATE_MARKERS = tuple(marker.encode(encoding)
                        for marker in ('jamendo', 'tracelab', 'trace-lab', 'ferrilaexperiment', '实验日志')
                        for encoding in ('utf-8', 'utf-16-le', 'utf-16-be'))
# Ignore comments and embedded documents. Only calls in the host can put
# AppKit into an application-wide modal session.
MODAL_CALL = re.compile(
    r'//[^\n]*|/\*.*?\*/|""".*?"""|"(?:\\.|[^"\\\n])*"|'
    r'(?P<call>\b(?:runModal|runModalSession|beginModalSession|presentAsModalWindow|'
    r'NSRun(?:Critical|Informational)?AlertPanel(?:RelativeToWindow)?)\s*\()', re.S)


def privacy_text(host, source):
    """Each optional Markdown paragraph declares its audience in the shared notice."""
    audience = {STANDARD: 'standard', EXPERIMENT: 'experiment'}.get(host)
    if not audience:
        raise ValueError('Unknown WebKit app identity')
    result = []
    for paragraph in source.split('\n\n'):
        if '<!-- webkit:' in paragraph:
            marker, _, paragraph = paragraph.partition('\n')
            match = re.fullmatch(r'<!-- webkit:(standard|experiment) -->', marker)
            if not match or not paragraph.strip() or '<!-- webkit:' in paragraph:
                raise ValueError('Invalid edition marker in PRIVACY.md')
            if match[1] != audience:
                continue
        result.append(paragraph)
    return '\n\n'.join(result)


def bundle_privacy(bundle, *, write=False):
    contents = bundle / 'Contents'
    host = plistlib.loads((contents / 'Info.plist').read_bytes())['CFBundleIdentifier']
    path = contents / 'Resources/PRIVACY.md'
    expected = privacy_text(host, (ROOT / 'PRIVACY.md').read_text(encoding='utf-8'))
    if write:
        path.write_text(expected, encoding='utf-8')
    elif not path.is_file() or path.read_text(encoding='utf-8') != expected:
        raise ValueError('Bundled PRIVACY.md does not match the WebKit edition')


def conditional_blocks(source):
    """Yield each Swift compiler branch independently, including nested branches."""
    stack = []
    for match in re.finditer(r'^[ \t]*#(if|elseif|else|endif)\b([^\n]*)', source, re.M):
        directive, condition = match.groups()
        if directive != 'if' and stack:
            previous, start = stack.pop()
            yield previous, source[start:match.start()]
        if directive != 'endif':
            stack.append((condition, match.end()))


def check_sources(root=ROOT):
    # The bundle identifier is for names and storage. A private compiler
    # switch must guard its integration, never a second implementation of a task.
    blocking = []
    for folder in ('Orvlet', 'Tests/AppChecks'):
        for path in (root / folder).rglob('*.swift'):
            if path == root / 'Orvlet/App/FerrilaEdition.swift':
                continue
            source = path.read_text(encoding='utf-8')
            # An app-modal session disables the status menu, including Quit.
            # Window sheets and modeless panels leave it available.
            if folder == 'Orvlet':
                for match in MODAL_CALL.finditer(source):
                    if not match['call']:
                        continue
                    line = source.count('\n', 0, match.start()) + 1
                    blocking.append(f'{path.relative_to(root)}:{line}')
            if re.search(r'\bisExperiment\b', source):
                raise ValueError(f'{path}: use the shared implementation in both editions')
            for condition, body in conditional_blocks(source):
                for flag in re.findall(r'\bFERRILA_(\w+)', condition):
                    if flag == 'JAMENDO' and ('jamendo' in body.lower() or 'provider' in body):
                        continue
                    if flag == 'TRACELAB' and 'tracelab' in body.lower():
                        continue
                    raise ValueError(f'{path}: unrelated private feature switch {flag}')
                if 'canImport(Sparkle)' in condition and not re.search(r'Update|updates|WebKitRelease', body):
                    raise ValueError(f'{path}: unrelated updater switch')
    if blocking:
        raise ValueError('App-modal calls block Quit. Use a sheet or a modeless prompt in ' + ', '.join(sorted(blocking)))


def check_bundle(bundle):
    bundle_privacy(bundle)
    contents = bundle / 'Contents'
    info = plistlib.loads((contents / 'Info.plist').read_bytes())
    host = info['CFBundleIdentifier']
    if host not in (STANDARD, EXPERIMENT):
        raise ValueError('Unknown WebKit app identity')
    for service in ('SelectionReader', 'ProgramRunner'):
        path = contents / 'XPCServices' / f'{service}.xpc/Contents/Info.plist'
        if plistlib.loads(path.read_bytes())['CFBundleIdentifier'] != f'{host}.{service}':
            raise ValueError(f'Mismatched {service} identity')
    resources = contents / 'Resources'
    library = contents / 'Frameworks/Sparkle.framework'
    binary = (contents / 'MacOS' / info['CFBundleExecutable']).read_bytes().lower()
    if b'www.youtube.com' not in binary:
        raise ValueError('Missing WebKit music service')
    if host == EXPERIMENT:
        if 'SUFeedURL' in info or 'SUPublicEDKey' in info or library.exists() or b'@rpath/sparkle.framework/' in binary:
            raise ValueError('Private WebKit builds cannot use the public updater')
        if not (resources / 'trace-lab.js').is_file() or b'api.jamendo.com' not in binary:
            raise ValueError('Missing private WebKit integration')
        return
    if any(tag in binary for tag in PRIVATE_MARKERS):
        raise ValueError('Private music or logging code in the standard executable')
    for path in resources.rglob('*'):
        name = path.name.lower().encode()
        data = path.read_bytes().lower() if path.is_file() else b''
        if any(tag in name or tag in data for tag in PRIVATE_MARKERS):
            raise ValueError(f'Private music or logging resource in the standard app: {path.name}')
    if (not library.is_dir() or b'@rpath/sparkle.framework/' not in binary or
            info.get('SUFeedURL') != f'{webkit_updates.RELEASES}/latest/download/{webkit_updates.FEED}' or
            info.get('SUPublicEDKey') != webkit_updates.PUBLIC or
            not all(info.get(key) is True for key in ('SUEnableInstallerLauncherService', 'SURequireSignedFeed',
                                                      'SUVerifyUpdateBeforeExtraction'))):
        raise ValueError('Standard WebKit requires the configured signed updater')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--prepare-privacy', type=Path)
    args = parser.parse_args()
    if args.prepare_privacy:
        bundle_privacy(args.prepare_privacy, write=True)
    else:
        check_sources()
        print('Verified shared WebKit source boundaries')
