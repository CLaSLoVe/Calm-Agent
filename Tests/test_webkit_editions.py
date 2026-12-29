"""Exercise the signed-app release checks without requiring Xcode or a private key."""
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import webkit_editions as editions
import webkit_updates as updates


class WebKitEditions(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_scoped_integrations_only(self):
        source = self.root / 'Orvlet/App/Feature.swift'
        source.parent.mkdir(parents=True)
        common = 'handleIntent()\n#if FERRILA_JAMENDO\nJamendo.search()\n#endif\n'
        source.write_text(common)
        editions.check_sources(self.root)
        for condition in ['if FerrilaEdition.isExperiment { run() }',
                          '#if FERRILA_JAMENDO\nrouteTask()\n#endif',
                          '#if FERRILA_TRACELAB\nlayout()\n#endif',
                          '#if FERRILA_EXPERIMENT\nrun()\n#endif',
                          '#if canImport(Sparkle)\nrun()\n#endif']:
            with self.subTest(condition=condition):
                source.write_text(common + condition)
                with self.assertRaises(ValueError):
                    editions.check_sources(self.root)

    def test_menu_remains_available_during_prompts(self):
        source = self.root / 'Orvlet/Presentation/Feature.swift'
        source.parent.mkdir(parents=True)
        source.write_text('panel.begin { response in done(response) }\n'
                          'await panel.beginSheetModal(for: window)\n'
                          '// Avoid alert.runModal()\nlet example = "runModal()"')
        editions.check_sources(self.root)
        for call in ['dialog.runModal()', 'NSApp.runModal(for: window)', 'NSApp.beginModalSession(for: window)',
                     'controller.presentAsModalWindow(other)', 'NSRunCriticalAlertPanel("Title", "Body")']:
            with self.subTest(call=call):
                source.write_text(call)
                with self.assertRaisesRegex(ValueError, 'App-modal calls block Quit'):
                    editions.check_sources(self.root)

    def bundle(self, host):
        app = self.root / (host + '.app')
        contents = app / 'Contents'
        for folder in ('Resources', 'MacOS'):
            (contents / folder).mkdir(parents=True)
        info = dict(CFBundleIdentifier=host, CFBundleExecutable='Ferrila')
        binary = b'www.youtube.com'
        if host == editions.EXPERIMENT:
            binary += b' api.jamendo.com'
            (contents / 'Resources/trace-lab.js').write_text('window.ferrilaExperiment')
        else:
            binary += b' @rpath/Sparkle.framework/Sparkle'
            (contents / 'Frameworks/Sparkle.framework').mkdir(parents=True)
            info.update(SUFeedURL=updates.RELEASES + '/latest/download/' + updates.FEED,
                        SUPublicEDKey=updates.PUBLIC, SUEnableInstallerLauncherService=True,
                        SURequireSignedFeed=True, SUVerifyUpdateBeforeExtraction=True)
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
        editions.bundle_privacy(app, write=True)
        (contents / 'MacOS/Ferrila').write_bytes(binary)
        for name in ('ProgramRunner', 'SelectionReader'):
            folder = contents / f'XPCServices/{name}.xpc/Contents'
            folder.mkdir(parents=True)
            (folder / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier=f'{host}.{name}')))
        editions.check_bundle(app)
        return app

    def test_standard_forbids_private_code_and_resources(self):
        app = self.bundle(editions.STANDARD)
        exe = app / 'Contents/MacOS/Ferrila'
        data = exe.read_bytes()
        for unexpected in (b' Jamendo', b' TraceLab', b' TRACE-LAB'):
            with self.subTest(unexpected=unexpected):
                exe.write_bytes(data + unexpected)
                with self.assertRaises(ValueError):
                    editions.check_bundle(app)
        exe.write_bytes(data)
        for name in ('JamendoClientID.txt', 'trace-lab.js', 'combined.js'):
            with self.subTest(name=name):
                path = app / 'Contents/Resources' / name
                path.write_text('window.ferrilaExperiment' if name == 'combined.js' else '')
                with self.assertRaises(ValueError):
                    editions.check_bundle(app)
                path.unlink()

    def test_standard_rejects_experimental_text_in_bundled_documents(self):
        app = self.bundle(editions.STANDARD)
        resources = app / 'Contents/Resources'
        for name, text in [('PRIVACY.md', b'**TraceLab experiment logs.**'),
                           ('details.md', b'Jamendo'),
                           ('settings.strings', 'TraceLab'.encode('utf-16-le'))]:
            with self.subTest(name=name):
                path = resources / name
                path.write_bytes(text)
                with self.assertRaises(ValueError):
                    editions.check_bundle(app)
                path.unlink()
                editions.bundle_privacy(app, write=True)
                editions.check_bundle(app)

    def test_bilingual_notice_tracks_the_actual_bundle(self):
        standard = self.bundle(editions.STANDARD)
        private = self.bundle(editions.EXPERIMENT)
        for app in (standard, private):
            policy = (app / 'Contents/Resources/PRIVACY.md').read_text()
            self.assertNotIn('<!-- webkit:', policy)
            for title in ('中文', 'English'):
                section = policy.split('## ' + title + '\n', 1)[1].split('\n## ', 1)[0]
                self.assertIn('Ferrila', section)
                self.assertEqual('TraceLab' in section, app == private)
                self.assertEqual('Jamendo' in section, app == private)
                self.assertEqual('Sparkle' in section, app == standard)
        path = Path('Contents/Resources/PRIVACY.md')
        (private / path).write_bytes((standard / path).read_bytes())
        with self.assertRaises(ValueError):
            editions.check_bundle(private)

    def test_unknown_privacy_audience_fails_closed(self):
        for invalid in ('<!-- webkit:future -->\nHidden', '<!-- webkit:experiment -->',
                        'Shared\n<!-- webkit:standard -->\nUpdates'):
            with self.assertRaises(ValueError):
                editions.privacy_text(editions.STANDARD, invalid)

    def test_standard_requires_original_signed_update_channel(self):
        app = self.bundle(editions.STANDARD)
        path = app / 'Contents/Info.plist'
        info = plistlib.loads(path.read_bytes())
        for key in (key for key in info if key.startswith('SU')):
            with self.subTest(key=key):
                path.write_bytes(plistlib.dumps({k: v for k, v in info.items() if k != key}))
                with self.assertRaises(ValueError):
                    editions.check_bundle(app)
        path.write_bytes(plistlib.dumps(info))
        (app / 'Contents/Frameworks/Sparkle.framework').rmdir()
        with self.assertRaises(ValueError):
            editions.check_bundle(app)

    def test_private_cannot_use_public_feed_or_production_service(self):
        app = self.bundle(editions.EXPERIMENT)
        path = app / 'Contents/Info.plist'
        original = path.read_bytes()
        info = plistlib.loads(original)
        info['SUFeedURL'] = updates.RELEASES
        path.write_bytes(plistlib.dumps(info))
        with self.assertRaises(ValueError):
            editions.check_bundle(app)
        path.write_bytes(original)
        service = app / 'Contents/XPCServices/SelectionReader.xpc/Contents/Info.plist'
        service.write_bytes(plistlib.dumps(dict(CFBundleIdentifier=editions.STANDARD + '.SelectionReader')))
        with self.assertRaises(ValueError):
            editions.check_bundle(app)


if __name__ == '__main__':
    unittest.main()
