#!/usr/bin/env python3
"""Run local Debug-app suites, or an explicitly selected live generation benchmark."""
from __future__ import annotations
from acceptance_model import require_standard_transport

import argparse
import contextlib
import re
import datetime
import json
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import time
import tempfile
from pathlib import Path
from urllib.request import urlopen

if os.name != 'nt':
    from build_workspace import acquire_build_slot, native_check_profile, use_workspace

ROOT = Path(__file__).resolve().parents[1]
COMPOSITION_LIVE = ('partial-delivery-live', 'program-call-live', 'resource-binding-live', 'program-library-live', 'runtime-event-live')
SUITES = {
    **{name: ('--composer-input-check', f'orvlet-{name}.json') for name in COMPOSITION_LIVE},
    'delivery-restart': ('--generative-latency', 'delivery-restart'),
    'card-connections': ('--state-machine-check', 'orvlet-card-connections-checks.json'),
    'card-connections-live': ('--state-machine-check', 'orvlet-card-connections-live-checks.json'),
    'webkit-session': ('--state-machine-check', 'orvlet-webkit-session-checks.json'),
    'settings-motion': ('--state-machine-check', 'orvlet-settings-motion-checks.json'),
    'core': ('--state-machine-check', 'orvlet-core-checks.json'),
    'tracelab': ('--state-machine-check', 'orvlet-tracelab-checks.json'),
    'card-contracts': ('--state-machine-check', 'orvlet-card-contracts-checks.json'),
    'library': ('--state-machine-check', 'orvlet-library-checks.json'),
    'card-windows': ('--state-machine-check', 'orvlet-card-windows-checks.json'),
    'timer-cadence': ('--state-machine-check', 'orvlet-timer-cadence-checks.json'),
    'memory': ('--memory-check', 'orvlet-memory-checks.json'),
    'command-intake': ('--check-card-runtime', 'orvlet-command-intake.json'),
    'confirmation': ('--composer-input-check', 'orvlet-confirmation-checks.json'),
    'composer-input': ('--composer-input-check', 'orvlet-composer-input-checks.json'),
    'state-machines': ('--state-machine-check', 'orvlet-state-machine-checks.json'),
    'system-browser': ('--system-browser-check', 'orvlet-system-browser-checks.json'),
    'native-browser': ('--native-browser-check', 'orvlet-native-browser-checks.json'),
    'source-lookup-live': ('--generative-latency', 'orvlet-source-lookup-live.json'),
    'prediction-live': ('--composer-input-check', 'orvlet-prediction-live.json'),
    'combinations-live': ('--composer-input-check', 'orvlet-combinations-live.json'),
    'resource-file-live': ('--composer-input-check', 'orvlet-resource-file-live.json'),
    **{name: ('--composer-input-check', f'orvlet-{name}.json') for name in ('single-image-live','photo-card-live')},
    'resources-live': ('--composer-input-check', 'orvlet-resources-live.json'),
    'project-runtime': ('--composer-input-check', 'orvlet-project-runtime.json'),
    'host-tools': ('--composer-input-check', 'orvlet-host-tools.json'),
    'public-assets-live': ('--composer-input-check', 'orvlet-public-assets-live.json'),
    'project-live': ('--composer-input-check', 'orvlet-project-live.json'),
    'generalization-live': ('--composer-input-check', 'orvlet-generalization-live.json'),
    'workflow-live': ('--composer-input-check', 'orvlet-workflow-live.json'),
    'attachments-live': ('--composer-input-check', 'orvlet-attachments-live.json'),
    'collection-live': ('--composer-input-check', 'orvlet-collection-live.json'),
    'dialogue-live': ('--composer-input-check', 'orvlet-dialogue-live.json'),
    'intent-live': ('--composer-input-check', 'orvlet-intent-live.json'),
    'native-grouped': ('--native-browser-check', 'orvlet-native-grouped.json'),
    'native-adguard': ('--native-browser-check', 'orvlet-native-adguard.json'),
    'native-video': ('--native-browser-check', 'orvlet-native-video-checks.json'),
    'model-api': ('--model-api-check', 'orvlet-model-api-checks.json'),
    'local-data': ('--local-data-check', 'orvlet-local-data-checks.json'),
    'builtin-cards': ('--builtin-cards-check', 'orvlet-builtin-cards-checks.json'),
    'setup': ('--setup-check', 'orvlet-setup-checks.json'),
    'task-history': ('--task-history-check', 'orvlet-task-history-checks.json'),
    'self': ('--self-check', 'orvlet-checks.json'),
    'consistency': ('--consistency-check', 'orvlet-consistency-checks.json'),
    'side-screen': ('--side-screen-check', 'orvlet-side-screen-checks.json'),
    'command-window': ('--command-window-check', 'orvlet-command-window-checks.json'),
    'listening': ('--listening-check', 'orvlet-listening-checks.json'),
    'music': ('--music-check', 'orvlet-music-check.json'),
    'motion': ('--motion-check', 'orvlet-motion-checks.json'),
    'readings': ('--data-reading-check', 'orvlet-reading-checks.json'),
    'generation': ('--generation-recovery-check', 'orvlet-generation-checks.json'),
    'source-window': ('--source-window-check', 'orvlet-motion-checks.json'),
    'protection': ('--protection-check', 'orvlet-protection-checks.json'),
}


# Only these suites are audited to avoid visible windows, activation and user media.
BACKGROUND_SUITES = ('composer-input', 'state-machines', 'model-api', 'memory')


def select_suites(suites, full, show_ui):
    if full:
        return [name for name in SUITES if name not in (*COMPOSITION_LIVE, 'core', 'card-connections-live', 'native-video', 'source-lookup-live', 'prediction-live', 'workflow-live', 'generalization-live', 'resources-live', 'single-image-live', 'photo-card-live', 'resource-file-live', 'project-live', 'public-assets-live', 'project-runtime', 'combinations-live', 'attachments-live', 'collection-live', 'dialogue-live', 'intent-live', 'native-adguard')] if show_ui else list(BACKGROUND_SUITES)
    selected = list(dict.fromkeys(suites or ['core']))
    if 'state-machines' in selected and 'core' in selected:
        selected.remove('core')
    return selected


def verify_report(path: Path, started: float) -> int:
    if not path.is_file() or path.stat().st_mtime < started:
        raise RuntimeError('Missing or stale suite report')
    report = json.loads(path.read_text())
    checks = report.get('checks') if isinstance(report, dict) else None
    if not checks or not isinstance(checks, (list, dict)):
        raise RuntimeError('Missing or malformed suite checks')
    if isinstance(checks, dict) and not all(value is True for value in checks.values()):
        raise RuntimeError('A named check did not pass')
    count = len(checks)
    # An interrupted legacy suite can report all completed checks as passed plus an error.
    if (report.get('error') or ('ok' not in report and 'passed' not in report)
            or ('ok' in report and report['ok'] is not True)
            or ('passed' in report and (type(report['passed']) is not int or report['passed'] != count))):
        raise RuntimeError('Suite report did not confirm success; inspect local logs')
    return count


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    build_mode = parser.add_mutually_exclusive_group()
    build_mode.add_argument('--skip-build', action='store_true')
    build_mode.add_argument('--native', action='store_true', help='Build and test native Chromium in a temporary directory')
    parser.add_argument('--experiment', action='store_true', help='Run the same WebKit checks with the private integrations enabled')
    parser.add_argument('--cef', choices=['standard', 'media'], help='Select the CEF distribution for --native')
    parser.add_argument('--app', type=Path, help='Explicit native test executable')
    parser.add_argument('--generative-latency', type=Path, metavar='REPORT_DIR',
                        help='Opt in to a live provider benchmark with synthetic requests in offscreen windows')
    parser.add_argument('--latency-repeats', type=int, choices=range(1, 11), metavar='N', default=1,
                        help='Independent cold-design trials per synthetic task (1–10)')
    parser.add_argument('--latency-case', metavar='CASE', help='Run one named synthetic case')
    parser.add_argument('--full', action='store_true', help='Run all background-safe suites; add --show-ui for visible UI suites')
    parser.add_argument('--show-ui', action='store_true', help='Explicitly allow test windows and focus changes')
    parser.add_argument('suites', nargs='*', help='Default: core. Available: ' + ', '.join(SUITES))
    args = parser.parse_args()
    if args.cef and not args.native:
        parser.error('--cef requires --native')
    if not args.generative_latency and (args.latency_case or args.latency_repeats != 1):
        parser.error('Latency options require the live benchmark')
    if args.generative_latency and (args.full or args.suites or args.show_ui):
        parser.error('Run the background live benchmark separately from local suites')
    if args.full and args.suites:
        parser.error('Choose --full or explicit suites, not both')
    selected = select_suites(args.suites, args.full, args.show_ui)
    if args.full and not args.experiment:
        selected = [name for name in selected if name != 'tracelab']
    if selected == ['tracelab']:
        args.experiment = True
    elif 'tracelab' in selected and not args.experiment:
        parser.error('Pass --experiment to run other checks alongside tracelab')
    if args.native and (args.experiment or 'tracelab' in selected):
        parser.error('Private integrations require the WebKit build')
    if any(name not in SUITES for name in selected):
        parser.error('Only local suite names are accepted: ' + ', '.join(SUITES))
    if not args.show_ui and any(name not in (*BACKGROUND_SUITES, *COMPOSITION_LIVE, 'command-intake', 'host-tools', 'delivery-restart', 'confirmation', 'core', 'tracelab', 'settings-motion', 'webkit-session', 'card-connections', 'card-connections-live', 'library', 'card-contracts', 'card-windows', 'timer-cadence', 'task-history', 'system-browser', 'native-browser', 'native-video', 'native-adguard', 'native-grouped', 'source-lookup-live', 'prediction-live', 'workflow-live', 'generalization-live', 'resources-live', 'single-image-live', 'photo-card-live', 'resource-file-live', 'project-live', 'public-assets-live', 'project-runtime', 'combinations-live', 'attachments-live', 'collection-live', 'dialogue-live', 'intent-live') for name in selected):
        parser.error('This suite may show windows. Use background suites by default; --show-ui is an explicit opt-in.')
    def interrupted(signum, frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    if sys.platform != 'darwin':
        parser.error('Native checks require a logged-in macOS desktop session')
    if any(name in selected for name in ('composer-input', 'core', 'command-intake')):
        subprocess.run([sys.executable, str(ROOT / 'scripts/intent_boundary.py')], check=True)
    executable = Path('Build/Products/Debug/Ferrila.app/Contents/MacOS/Ferrila')
    if args.native and args.app:
        parser.error('--native builds its own test executable')
    acquire_build_slot()
    if args.skip_build:
        if args.experiment:
            executable = Path('Build/Products/Debug/Ferrila 实验版.app/Contents/MacOS/Ferrila')
        app = args.app.resolve() if args.app else ROOT / '.build' / executable
        if not app.is_file():
            parser.error('Debug app missing; build a Debug app or omit --skip-build')
        return run_suites(args, parser, selected, app)

    with tempfile.TemporaryDirectory(prefix='orvlet-test-build-') as temporary:
        build_root = Path(temporary)
        if args.native:
            subprocess.run([sys.executable, str(ROOT / 'scripts/build-native-chromium.py'),
                            'Debug', '--build-root', temporary, *(['--cef', args.cef] if args.cef else [])],
                           cwd=ROOT, check=True)
        else:
            variant = ['--experiment'] if args.experiment else []
            subprocess.run([str(ROOT / 'scripts/build.sh'), 'Debug', *variant], cwd=ROOT, check=True,
                           env={**os.environ, 'ORVLET_DERIVED_DATA': temporary})
        app = args.app.resolve() if args.app else build_root / executable
        if not app.is_file():
            parser.error('Debug test executable missing')
        return run_suites(args, parser, selected, app)


@contextlib.contextmanager
def experiment_state():
    """Remove only UUID test domains registered in this suite, even after a process timeout."""
    with tempfile.TemporaryDirectory(prefix="orvlet-experiment-") as state:
        try:
            yield state
        finally:
            for marker in Path(state).iterdir():
                if not re.fullmatch(r"orvlet\.experiment\.[A-F0-9]{8}(?:-[A-F0-9]{4}){3}-[A-F0-9]{12}", marker.name):
                    continue
                def populated():
                    result = subprocess.run(["/usr/bin/defaults", "export", marker.name, "-"], capture_output=True)
                    return result.returncode == 0 and bool(plistlib.loads(result.stdout))
                if populated():
                    subprocess.run(["/usr/bin/defaults", "delete", marker.name], capture_output=True, check=True)
                    if populated():
                        raise RuntimeError("Test preferences survived cleanup")


def check_menu_quit(app, output):
    # Require the final lifecycle receipt AND actual process exit. Killing a
    # timed-out test process, or merely enabling the item, cannot satisfy this.
    for mode in ('normal', 'stalled', 'system-normal', 'system-stalled'):
        command = [str(app), '--state-machine-check', '--background-checks', '--check-menu-quit']
        if mode.startswith('system-'):
            command.append('--system-quit')
        if mode.endswith('stalled'):
            command.append('--stalled-cleanup')
        log = output / f'quit-{mode}.log'
        with experiment_state() as state, log.open('w') as stream:
            subprocess.run(command, cwd=ROOT, env={**os.environ, 'ORVLET_CHECK_STATE': state},
                           stdout=stream, stderr=stream, timeout=30, check=True)
        if f'Verified menu quit {mode} in ' not in log.read_text(errors='replace'):
            raise RuntimeError(f'Missing applicationWillTerminate receipt in {log}')


def run_suites(args, parser, selected, app):
    if not args.native:
        from webkit_editions import STANDARD, EXPERIMENT
        info = app.parent.parent / 'Info.plist'
        identity = plistlib.loads(info.read_bytes()).get('CFBundleIdentifier') if info.is_file() else None
        if args.experiment != (identity == EXPERIMENT):
            parser.error('The selected Debug app does not match the requested edition')
        if identity in (STANDARD, EXPERIMENT):
            print('Testing', identity, flush=True)
    if args.app or args.skip_build or args.generative_latency or 'model-api' in selected or any(name.endswith('-live') for name in selected):
        require_standard_transport(app)
    if args.generative_latency:
        folder = args.generative_latency.resolve()
        folder.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='orvlet-live-card-profile-') as profile, experiment_state() as state:
            return subprocess.run([str(app), '--generative-latency', '--allow-live-services', '--background-checks'],
                cwd=ROOT, env={**os.environ, 'ORVLET_NATIVE_CHECK_PROFILE': profile, 'ORVLET_CHECK_STATE': state,
                               'ORVLET_LATENCY_OUTPUT': str(folder), 'ORVLET_LATENCY_REPEATS': str(args.latency_repeats),
                               **({'ORVLET_LATENCY_CASE': args.latency_case} if args.latency_case else {})},
                timeout=480 * args.latency_repeats).returncode
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind(('127.0.0.1', 19244))
        except OSError:
            parser.error('Port 19244 is already occupied; stop the old fixture before running')
    stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    output = ROOT / '.local/checks' / stamp
    output.mkdir(parents=True)
    with (output / 'fixture.log').open('w') as log:
        server = subprocess.Popen([sys.executable, str(ROOT / 'Tests/mock_server.py')], cwd=ROOT, stdout=log, stderr=log)
        try:
            ready = False
            for _ in range(40):
                if server.poll() is not None:
                    raise RuntimeError('Fixture failed to start; inspect its local log')
                try:
                    with urlopen('http://127.0.0.1:19244/fixture', timeout=1) as response:
                        ready = b'Test library' in response.read()
                    if ready:
                        break
                except OSError:
                    time.sleep(0.1)
            if not ready:
                raise RuntimeError('Fixture did not become ready')
            total = 0
            failed = []
            for name in selected:
                if not args.native and name in ("project-runtime","composer-input"):
                    from project_test_dependencies import prepare
                    prepare(ROOT)
                flag, filename = SUITES[name]
                report = (output if name in ('source-lookup-live', 'command-intake') else Path('/tmp')) / filename
                try:
                    command = [str(app), flag] + ([] if args.show_ui else ['--background-checks'])
                    if name == 'delivery-restart':
                        for case in ('delivery-restart', 'journal-fault'):
                            directory = output / case
                            directory.mkdir()
                            with experiment_state() as state, tempfile.TemporaryDirectory() as profile:
                                env = {**os.environ, 'ORVLET_CHECK_STATE':state, 'ORVLET_NATIVE_CHECK_PROFILE':profile,
                                       'ORVLET_LATENCY_CASE':case, 'ORVLET_LATENCY_OUTPUT':str(directory)}
                                for expected in (73, 0):
                                    with (directory / 'process.log').open('a') as stream:
                                        code = subprocess.run([str(app),flag,'--background-checks'], cwd=ROOT, env=env,
                                                              stdout=stream,stderr=subprocess.STDOUT,timeout=75).returncode
                                    if code != expected:
                                        raise RuntimeError(f'{case} exited {code}, expected {expected}. See {directory}/process.log')
                        total += 2
                        print('delivery-restart: both process pairs passed', flush=True)
                        continue
                    if name == 'command-intake':
                        # This entry point returns its report on stdout, even in an unsigned Debug app.
                        with experiment_state() as state, tempfile.TemporaryDirectory() as profile:
                            env = {**os.environ, 'ORVLET_CHECK_STATE':state, 'ORVLET_NATIVE_CHECK_PROFILE':profile}
                            started = time.time()
                            with report.open('wb') as stream:
                                subprocess.run([str(app),flag,'--background-checks','--command-intake-only','--isolated-web-session'],
                                               cwd=ROOT, env=env, stdout=stream, timeout=60, check=True)
                            count = verify_report(report, started)
                        total += count
                        print(f'{name}: {count} checks passed', flush=True)
                        continue
                    if name == 'confirmation':
                        command.append('--confirmation-only')
                    if name == 'card-contracts':
                        command.append('--card-contracts-only')
                    if name == 'library':
                        command.append('--library-only')
                    if name == 'card-windows':
                        command.append('--card-windows-only')
                    if name == 'webkit-session':
                        command.append('--isolated-web-session')
                    if name == 'timer-cadence':
                        command.append('--timer-cadence-only')
                    if name == 'card-connections-live':
                        command.append('--allow-live-services')
                    if name in ('core', 'tracelab', 'settings-motion', 'webkit-session', 'card-connections', 'card-connections-live'):
                        command.append(f'--{name}-only')
                    count = 0
                    native = name in ('native-browser', 'native-video', 'native-adguard', 'native-grouped')
                    if name == 'native-grouped':
                        command.append('--verify-grouped-playback')
                    if name == 'native-adguard':
                        command.append('--verify-adguard-only')
                    if name == 'source-lookup-live':
                        command.append('--allow-live-services')
                    if name == 'prediction-live':
                        command.extend(['--allow-live-services', '--verify-prediction-only'])
                    if name == 'combinations-live':
                        command.extend(['--allow-live-services', '--verify-combinations-only'])
                    if name in COMPOSITION_LIVE:
                        command.extend(['--allow-live-services', '--verify-composition-only', name, str(output.resolve())])
                    if name == 'resource-file-live':
                        command.extend(['--allow-live-services', '--verify-resources-only', '--resource-file'])
                    if name in ('single-image-live','photo-card-live'):
                        command.extend(['--allow-live-services','--verify-resources-only','--'+name])
                    if name == 'resources-live':
                        command.extend(['--allow-live-services', '--verify-resources-only'])
                    if name == 'public-assets-live':
                        command.extend(['--allow-live-services','--public-assets'])
                    if name in ('host-tools', 'card-connections'):
                        command.append('--host-tools')
                    if name == 'project-runtime':
                        command.append('--project-runtime')
                    if name == 'project-live':
                        command.extend(['--allow-live-services', '--verify-project-only'])
                    if name == 'generalization-live':
                        command.extend(['--allow-live-services', '--verify-generalization-only'])
                    if name == 'workflow-live':
                        command.extend(['--allow-live-services', '--verify-workflow-only'])
                    if name == 'collection-live':
                        command.extend(['--allow-live-services', '--verify-attachments-only', '--collection-only'])
                    if name == 'attachments-live':
                        command.extend(['--allow-live-services', '--verify-attachments-only'])
                    if name == 'intent-live':
                        command.extend(['--allow-live-services', '--verify-intent-only'])
                    if name == 'dialogue-live':
                        command.extend(['--allow-live-services', '--verify-dialogue-only'])
                    profile_dir = native_check_profile() if native else tempfile.TemporaryDirectory(prefix='orvlet-native-check-')
                    if name == 'native-video':
                        command.append('--verify-live-video')
                    with profile_dir as profile, experiment_state() as state:
                        # Give navigation and large offscreen window batches their own
                        # WebKit process lifetimes. Keep a separate report for each.
                        sessions = [('', '--without-web-session'), ('-web', '--web-session-only'),
                                    ('-windows', '--window-session-only')] if name == 'state-machines' and not native else []
                        phases = len(sessions) if sessions else (4 if name == 'native-browser' else 1)
                        for phase in range(phases):
                            phase_started = time.time()
                            suffix = sessions[phase][0] if sessions else ['', '-restart', '-disabled', '-saved'][phase]
                            with (output / f'{name}{suffix}.log').open('w') as suite_log:
                                try:
                                    if sessions:
                                        phase_flags = [sessions[phase][1]]
                                    else:
                                        phase_flags = ['--verify-native-persistence'] if phase else []
                                        if phase >= 2: phase_flags.append('--verify-native-disabled')
                                        if phase == 3: phase_flags.append('--verify-saved-logins')
                                    subprocess.run(command + phase_flags, cwd=ROOT,
                                        env={**os.environ, 'ORVLET_NATIVE_CHECK_PROFILE': profile, 'ORVLET_CHECK_STATE': state,
                                             **({'ORVLET_RESOURCE_REPORT':str(output.resolve())} if name in ('resources-live','single-image-live','photo-card-live') else {}),
                                             **({'ORVLET_LATENCY_CASE':'primary-source', 'ORVLET_LATENCY_OUTPUT':str(output.resolve())} if name == 'source-lookup-live' else {}),
                                             **({'TMPDIR': str(Path(profile).parent)} if native else {})},
                                        stdout=suite_log, stderr=suite_log, timeout=420 if name == 'source-lookup-live' else 240, check=True)
                                finally:
                                    # Keep each phase's own report, including a fresh failure report.
                                    if report.parent != output and report.is_file() and report.stat().st_mtime >= phase_started:
                                        shutil.copy2(report, output / (report.stem + suffix + '.json'))
                                    native_log = Path(profile) / 'chromium.log'
                                    if name == 'native-browser' and native_log.is_file():
                                        shutil.copy2(native_log, output / f'chromium{suffix}.log')
                            count += verify_report(report, phase_started)
                    if name in ('core', 'state-machines') and not args.native and not args.show_ui:
                        check_menu_quit(app, output)
                        count += 2
                    total += count
                    print(f'{name}: {count} checks passed', flush=True)
                except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
                    failed.append(name)
                    code = f', exit {error.returncode}' if isinstance(error, subprocess.CalledProcessError) else ''
                    print(f'{name}: FAILED ({type(error).__name__}{code} {error if isinstance(error, RuntimeError) else ""}); continuing independent suites', flush=True)
            result = {'ok': not failed, 'passedChecks': total, 'suites': selected, 'failedSuites': failed}
            (output / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
            print(f'{"FAIL" if failed else "PASS"}: {total} checks. Local evidence: {output.relative_to(ROOT)}')
            return 1 if failed else 0
        finally:
            server.terminate()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()


if __name__ == '__main__':
    if sys.argv[1:2] == ['--windows']:
        if os.name != 'nt':
            use_workspace()
        sys.exit(subprocess.call([sys.executable, str(ROOT / 'Windows/build.py'), 'check', *sys.argv[2:]]))
    if os.name == 'nt':
        sys.exit('Use python scripts/check.py --windows for the Windows desktop checks.')
    use_workspace()
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print('Check run interrupted; test processes stopped.', file=sys.stderr)
        sys.exit(130)
    except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
        print(f'Check run failed ({type(error).__name__}); inspect .local/checks for details.', file=sys.stderr)
        sys.exit(1)
