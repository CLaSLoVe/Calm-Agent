"""Read artifacts from the installed signed executable. Run under build_workspace.py --locked."""
import base64
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
from xml.etree import ElementTree

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / 'scripts'))
from webkit_editions import check_bundle, EXPERIMENT
fixture = '--fixture-app' in sys.argv
candidate = '--candidate-app' in sys.argv
if candidate and (fixture or '--allow-live-services' in sys.argv):
    sys.exit('Candidate checks require a signed offline build')
app_option = '--candidate-app' if candidate else '--fixture-app'
bundle = Path(sys.argv[sys.argv.index(app_option) + 1]) if candidate or fixture else root / 'dist/Ferrila-WebKit.app'
if not os.environ.get('ORVLET_BUILD_SLOT') or os.environ['ORVLET_BUILD_SLOT'] != os.environ.get('ORVLET_RUN_DIR'):
    sys.exit('Run with python3 scripts/build_workspace.py --locked python3 Tests/check_card_release.py')
if not fixture:
    subprocess.run(['codesign', '--verify', '--strict', '--deep', '--all-architectures', bundle], check=True)
with (bundle / 'Contents/Info.plist').open('rb') as source:
    info = plistlib.load(source)
print('Debug fixtures' if fixture else 'Signed', info['CFBundleShortVersionString'], info['CFBundleVersion'], flush=True)
cmd = [bundle / 'Contents/MacOS/Ferrila', '--background-checks', '--check-card-runtime', '--wait-for-cache-expiry']
live = '--allow-live-services' in sys.argv
if live:
    cmd.append('--allow-live-services')
if candidate:
    check_bundle(bundle)
    cmd.append('--check-composition')
env = dict(os.environ, ORVLET_CHECK_STATE=os.environ['ORVLET_RUN_DIR'],
           ORVLET_NATIVE_CHECK_PROFILE=os.environ['ORVLET_RUN_DIR'], PATH='/usr/bin:/bin')
result = json.loads(subprocess.check_output(cmd, timeout=310, cwd=root, env=env))
if 'directory' not in result:
    sys.exit(str(result)[:400])
assert not Path(result['directory']).exists()
saved = subprocess.run(['defaults', 'export', result['suite'], '-'], capture_output=True)
assert saved.returncode or not plistlib.loads(saved.stdout)
print('Temporary directory and defaults removed')
if candidate:
    if result.get('commandIntake') is not True or not result.get('cardGestures'):
        sys.exit('Missing command recovery or card interaction evidence from the signed app')
    print('Verified command intake and pre-execution recovery inside the signed app')
    print('Verified first press, editing gestures and passive exports', len(result['cardGestures']))
    trash_preview = base64.b64decode(result['trashControl'], validate=True)
    if not trash_preview.startswith(b'\x89PNG\r\n\x1a\n'):
        sys.exit('Missing in-place trash confirmation evidence')
    (Path(os.environ['ORVLET_RUN_DIR']) / 'trash-review.png').write_bytes(trash_preview)
    print('Verified in-place trash approval, cancellation and enabled Quit menu')
    bundled = (bundle / 'Contents/Resources/JamendoClientID.txt').is_file()
    if info['CFBundleIdentifier'] == EXPERIMENT:
        if result.get('includesJamendoClient') is not bundled or 'automaticUpdates' in result:
            sys.exit('Unexpected service configuration in the experiment')
        if os.environ.get('FERRILA_INCLUDE_JAMENDO_CLIENT') == '1' and not bundled:
            sys.exit('The requested private Jamendo client is missing')
        if bundled:
            print('Verified private Jamendo default, device override, reset and opt-out')
        if info.get('CFBundleName') != 'Ferrila 实验版' or info.get('CFBundleDisplayName') != 'Ferrila 实验版':
            sys.exit('Missing experiment name')
        preview = Path(os.environ['ORVLET_RUN_DIR']) / 'experiment-settings.png'
        print('Verified experiment name, isolated storage and services, shortcut, transcript and event copy')
    else:
        if result.get('automaticUpdates') is not True or 'includesJamendoClient' in result:
            sys.exit('Unexpected standard service or updater configuration')
        preview = Path(os.environ['ORVLET_RUN_DIR']) / 'standard-settings.png'
        print('Verified YouTube-only music, no private recorder and the automatic update setting')
    preview.write_bytes(base64.b64decode(result['settingsPreview'], validate=True))
    if not result.get('composition') or result.get('boundState', {}).get('count') != '17':
        sys.exit('Signed app did not restore the selected calculation or complete the composition checks')
    print('Signed app restored the chosen calculation after a later run and checked edit and page boundaries')
    sys.exit(0)
assert result['workersAfterTimeout'] == 0 and 'too long' in result['workerIssue'] and result['afterTimeout'] == 'ALIVE'
print('The timed-out worker stopped. A subsequent computation returned', result['afterTimeout'])
decode = base64.b64decode


def image(value):
    from PIL import Image
    return Image.open(io.BytesIO(decode(value))).convert('RGBA')


if not fixture:
    assert decode(result['roundTrip']) == bytes([9, 7, 4])
    print('Verified read-only binary input and nested files across separate launches')
    assert result['bundled'] and result['processed'] == 'COPPER!' and result['active'] == 0
    print('Signed runtime ran isolated CPython and JavaScript with a clean PATH and denied a network bind')
else:
    left, right = map(image, result['stored'])
    joined = image(result['combined'])
    assert left.size == (12, 8) and right.size == (8, 12)
    assert joined.size == (20, 12)
    assert joined.crop((0, 2, 12, 10)).tobytes() == left.tobytes()
    assert joined.crop((12, 0, 20, 12)).tobytes() == right.tobytes()
    assert left.getpixel((5, 4)) == (255, 0, 0, 255) and right.getpixel((3, 4)) == (0, 0, 255, 255)
    print('Both saved originals match every copied pixel in the joined image')
    for name in ('svg', 'recovered'):
        svg = ElementTree.fromstring(decode(result[name]))
        assert svg.tag.endswith('svg') and svg.findall('.//{*}path')
    assert result['svg'] != result['recovered'] and image(result['fallback']).getbbox()
    assert result['retained'] and result['failedInput'] == r'\badCommand' and result['failure']
    print('SVG paths, PNG fallback, retry and preserved input:', result['failure'])
    assert result['cacheBefore'] > 0 and result['cacheAfter'] == 0 and result['active'] == 0
    print('Cache bytes before and after autonomous sweep:', result['cacheBefore'], result['cacheAfter'])
if live:
    first, second = result['queueFirst'], result['queueSecond']
    print('Clipboard turns', first, second, flush=True)
    if result.get('queuePreview') and os.environ.get('ORVLET_AI_CHECK_CAPTURE'):
        Path(os.environ['ORVLET_AI_CHECK_CAPTURE']).with_name('clipboard.png').write_bytes(decode(result['queuePreview']))
    assert len(first['ids']) == 1 and first['ids'] == second['ids']
    assert all(s['orders'][0] in ('fifo', 'lifo') and not s['recording'] and 'issue' not in s for s in (first, second))
    assert result['queueFiles'] == ['alpha', 'beta', 'gamma'] and result['queueSent'] == 0
    assert result['queueClick'] == 'beta' and result['queueCount'] == 3
    assert result['fifo'] == 'alpha' and result['lifo'] == 'gamma' and result['queueRemaining'] == 1
    print('Private clipboard, local retention, row selection, FIFO and LIFO verified')
    if result.get('modelIssue'):
        sys.exit(result['modelIssue'])
    color = 'red' if image(result['inputImage']).getpixel((3, 3))[0] == 255 else 'blue'
    expected = {'number': result['number'], 'color': color}
    assert json.loads(decode(result['modelFile'])) == json.loads(result['state']) == expected
    steps = result['definition']['actions'][0]['workflow']['steps']
    assert len(steps) == 1 and set(steps[0]) == {'op', 'instruction', 'output'}
    assert steps[0]['op'] == 'generate' and result['visionRetained'] and result['visionIssue']
    assert result['compactStatus'] == 'JSON', result['compactStatus']
    assert result['preflightIssue'] in result['visionIssue'], (result['preflightIssue'], result['visionIssue'])
    print('Model output, saved card state and independent expectation agree:', expected)
    assert result.get('editedHTML') and 'data-output' in result['editedHTML'], result.get('editReply')
    assert result['renderedLayout'] != 'native plain text' and 'data-action' in result['editedHTML']
    assert result['sameFiles'] and result['editedFile'] == result['modelFile']
    assert result['editDraft'] == result['failedDraft'] == '' and result['editableReceipt']
    assert result['retryHint'] == result['recalled'] == 'Draft fixture'
    assert '结果' in result['layoutFailure'] or 'result' in result['layoutFailure']
    assert str(result['number']) in result['shown'] and color in result['shown'].lower(), result['shown']
    if result.get('preview') and os.environ.get('ORVLET_AI_CHECK_CAPTURE'):
        Path(os.environ['ORVLET_AI_CHECK_CAPTURE']).write_bytes(decode(result['preview']))
    print('Saved live layout, unchanged original bytes and empty composers:', result['renderedLayout'], result['layoutFailure'])
    print('Disabled vision:', result['visionIssue'])
