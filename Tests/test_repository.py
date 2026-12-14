"""Portable regression coverage for publication guards and MCP capabilities."""
import importlib.util
import json
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sys.path.insert(0, str(ROOT / 'scripts'))
repository = load('repository_check', 'scripts/repository_check.py')
credentials = load('credential_check', 'scripts/credential_check.py')
runner = load('check_runner', 'scripts/check.py')
mcp = load('mcp_adapter', 'integrations/mcp/server.py')


class PublicationChecks(unittest.TestCase):
    def test_private_artifacts_are_rejected_even_if_tracked(self):
        for path in ['.build-old/app', '.backups/snapshot', '.local/result.json', 'dist/Orvlet.app/Contents/file', 'Orvlet.xcodeproj/xcuserdata/person/state', '.env.production', 'bridge.json', 'signing.p12', 'Tests/session.json', 'Tests/page.jsonl']:
            with self.subTest(path=path):
                self.assertTrue(repository.forbidden_path(path))

    def test_local_store_never_enters_source_or_bundle(self):
        for name in ['credentials-v1.json', 'Private/.credentials-write.tmp', 'CREDENTIALS-V1.JSON']:
            self.assertTrue(credentials.inspect(name, b'{}'))
            self.assertTrue(credentials.inspect(name, b'{}', bundle=True))
        renamed = json.dumps({'main.profile.synthetic': 'opaque-value'}).encode()
        self.assertTrue(credentials.inspect('backup.json', renamed))

    def test_bundle_scanner_omits_secret_values(self):
        key = 'sk-' + 'b' * 30
        findings = credentials.inspect('Contents/MacOS/Orvlet', key.encode(), bundle=True)
        self.assertTrue(findings)
        self.assertNotIn(key, '\n'.join(findings))

    def test_credential_urls_stay_within_one_binary_string(self):
        name = 'Contents/MacOS/Ferrila'
        for scheme in (b'http://', b'https://'):
            for split in (scheme + b'\0user:password@host', scheme + b'user:password\0@host'):
                self.assertFalse(credentials.inspect(name, split, bundle=True))
                literal = scheme + b'user:password@host'
                findings = credentials.inspect(name, split + b'\0' + literal + b'\0', bundle=True)
                self.assertEqual(findings, [name + ': credential URL; value omitted'])

    def test_staged_and_old_committed_keys_are_blocked(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'scripts').mkdir()
            for name in ['credential_check.py', 'repository_check.py']:
                shutil.copy2(ROOT / 'scripts' / name, root / 'scripts' / name)
            def git(*args):
                subprocess.run(['git', *args], cwd=root, check=True, capture_output=True)
            git('init', '-q')
            git('config', 'user.name', 'Synthetic test')
            git('config', 'user.email', 'test@example.invalid')
            git('config', 'commit.gpgsign', 'false')
            git('config', 'core.hooksPath', str(root / 'no-hooks'))
            key = 'sk-' + 'c' * 30
            source = root / 'config.txt'
            source.write_text(key)
            git('add', 'config.txt')
            source.write_text('safe replacement')
            def blocked(mode):
                result = subprocess.run([sys.executable, 'scripts/credential_check.py', mode], cwd=root, capture_output=True, text=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn('provider key', result.stdout)
                self.assertNotIn(key, result.stdout + result.stderr)
            blocked('--staged')
            git('commit', '-qm', 'Synthetic old revision')
            git('add', 'config.txt')
            git('commit', '-qm', 'Clean final revision')
            blocked('--history')

    def test_source_and_reviewed_docs_are_allowed(self):
        for path in ['Orvlet/App/OrvletApp.swift', 'Tests/mock_server.py', 'Tests/AppChecks/SelfCheck.swift', 'Orvlet/Resources/adblock-rules.json', 'README.md', '.env.example']:
            self.assertFalse(repository.forbidden_path(path))

    def test_secret_detection_never_echoes_the_value(self):
        sample = 'sk-' + 'a' * 30
        findings = repository.inspect_text('example.swift', sample)
        self.assertTrue(findings)
        self.assertNotIn(sample, '\n'.join(findings))

    def test_personal_paths_are_reported_without_the_value(self):
        sample = '/' + 'Users' + '/private-person/Documents/file'
        findings = repository.inspect_text('example.txt', sample)
        self.assertTrue(findings)
        self.assertNotIn('private-person', '\n'.join(findings))

    def test_dynamic_key_access_is_not_a_secret_literal(self):
        self.assertEqual(repository.inspect_text('example.py', "headers={'Authorization':'Bearer '+settings['token']}"), [])

    def test_script_mirrors_match(self):
        self.assertEqual((ROOT / 'Orvlet/Resources/browser.js').read_bytes(), (ROOT / 'integrations/browser/browser.js').read_bytes())


class CheckRunnerReports(unittest.TestCase):
    def test_stale_report_cannot_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'report.json'
            path.write_text(json.dumps({'ok': True, 'checks': ['one']}))
            with self.assertRaises(RuntimeError):
                runner.verify_report(path, time.time() + 1)

    def test_false_or_empty_success_cannot_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'report.json'
            for report in [{'ok': False, 'checks': ['one']}, {'ok': True, 'checks': []}]:
                path.write_text(json.dumps(report))
                with self.assertRaises(RuntimeError):
                    runner.verify_report(path, 0)

    def test_both_native_report_formats_are_supported(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'report.json'
            for report in [{'ok': True, 'checks': ['one']}, {'passed': 1, 'checks': ['one']},
                           {'ok': True, 'checks': {'saved': True}, 'error': ''}]:
                path.write_text(json.dumps(report))
                self.assertEqual(runner.verify_report(path, 0), 1)

    def test_partial_or_malformed_reports_are_not_success(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'report.json'
            for report in [{'passed': 1, 'checks': ['first'], 'error': 'next check failed'},
                           {'ok': False, 'passed': 1, 'checks': ['first']},
                           {'ok': True, 'passed': 0, 'checks': ['first']},
                           {'passed': True, 'checks': ['first']},
                           {'ok': True, 'checks': {'saved': False}},
                           {'ok': True, 'checks': 'partial'}, None]:
                with self.subTest(report=report):
                    path.write_text(json.dumps(report))
                    with self.assertRaises(RuntimeError):
                        runner.verify_report(path, 0)

    def test_default_runner_only_runs_core(self):
        self.assertEqual(runner.select_suites([], False, False), ['core'])
        self.assertEqual(runner.select_suites(['memory', 'memory'], False, False), ['memory'])
        self.assertEqual(runner.select_suites(['core', 'state-machines'], False, False), ['state-machines'])
        self.assertEqual(set(runner.select_suites([], True, False)),
                         {'composer-input', 'state-machines', 'model-api', 'memory'})
        self.assertNotIn('core', runner.select_suites([], True, True))


class MCPInterface(unittest.TestCase):
    def test_html_proposal_has_a_finish_path(self):
        tools = {t['name']: t for t in mcp.handle({'method': 'tools/list'})['tools']}
        schema = tools['orvlet_compose_ui']['inputSchema']
        self.assertIn('markup', schema['properties'])
        self.assertIn('markup', schema['required'])
        self.assertIn('actions', schema['properties'])
        self.assertIn('readings', schema['properties'])
        self.assertIn('media_playing', tools['orvlet_finish']['inputSchema']['properties']['outcome']['enum'])
        self.assertIn('orvlet_reuse_ui', tools)

    def test_list_tools_over_stdio_needs_no_app_or_credential(self):
        request = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'}) + '\n'
        result = subprocess.run([sys.executable, str(ROOT / 'integrations/mcp/server.py')], input=request, text=True, capture_output=True, check=True, timeout=5)
        response = json.loads(result.stdout)
        self.assertEqual(response['id'], 1)
        self.assertTrue(response['result']['tools'])


if __name__ == '__main__':
    unittest.main()
