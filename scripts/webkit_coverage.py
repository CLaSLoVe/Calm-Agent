"""Measure offline macOS WebKit checks on a private instrumented Debug build."""
import json
import os
from pathlib import Path
import subprocess
import sys
from datetime import datetime

from build_workspace import ROOT, acquire_build_slot, use_workspace
from check import select_suites

SUITES = ('core', 'model-api', 'delivery-restart', 'library', 'card-contracts',
          'state-machines', 'card-windows', 'timer-cadence', 'task-history',
          'confirmation', 'project-runtime', 'composer-input', 'memory')


def main():
    use_workspace()
    acquire_build_slot()
    selected = sys.argv[1:] or SUITES
    if set(selected) - set(SUITES):
        sys.exit('Expected offline WebKit suites only')
    work = Path(os.environ['ORVLET_RUN_DIR'])
    out = ROOT / '.local/checks' / datetime.now().strftime('%Y%m%d-%H%M%S-coverage')
    out.mkdir(parents=True)
    print(out, flush=True)
    config = work / 'coverage.xcconfig'
    config.write_text('OTHER_SWIFT_FLAGS = $(inherited) -profile-generate -profile-coverage-mapping\n'
                      'OTHER_LDFLAGS = $(inherited) -fprofile-instr-generate\n')
    build = work / 'instrumented'
    with (out / 'build.log').open('w') as log:
        subprocess.run(['scripts/build.sh', 'Debug'], cwd=ROOT, check=True, stdout=log,
                       stderr=subprocess.STDOUT, env=dict(os.environ, ORVLET_DERIVED_DATA=str(build),
                                                         XCODE_XCCONFIG_FILE=str(config)))
    binary = build / 'Build/Products/Debug/Ferrila.app/Contents/MacOS/Ferrila'
    image = binary.with_name('Ferrila.debug.dylib')
    if not image.exists():
        image = binary
    profile = work / 'measured.profdata'
    result = subprocess.run([sys.executable, 'scripts/check.py', '--skip-build', '--app', str(binary),
                             *selected], cwd=ROOT, env=dict(os.environ, LLVM_PROFILE_FILE=str(work / '%m.profraw')))
    raw = sorted(work.glob('*.profraw'))
    if not raw:
        sys.exit('No profiles emitted. No coverage claim can be made.')
    subprocess.run(['xcrun', 'llvm-profdata', 'merge', '-sparse', *raw, '-o', profile], check=True)
    command = ['xcrun', 'llvm-cov', 'export', str(image), '-instr-profile', str(profile), str(ROOT / 'Orvlet')]
    report = json.loads(subprocess.check_output([*command, '-summary-only']))['data'][0]
    seen = {Path(f['filename']).resolve() for f in report['files']}
    report['unmappedSwift'] = sorted(str(p.relative_to(ROOT)) for p in (ROOT / 'Orvlet').rglob('*.swift') if p not in seen)
    report['requestedSuites'] = selected
    report['suites'] = select_suites(selected, full=False, show_ui=False)
    report['exit'] = result.returncode
    (out / 'coverage.json').write_text(json.dumps(report, indent=2))
    with (out / 'lines.lcov').open('wb') as log:
        subprocess.run([*command, '-format=lcov'], stdout=log, check=True)
    print(report['totals'], flush=True)
    return result.returncode


if __name__ == '__main__':
    sys.exit(main())
