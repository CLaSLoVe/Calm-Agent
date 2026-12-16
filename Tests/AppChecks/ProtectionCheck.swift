#if DEBUG
    import AppKit
    import WebKit

    @MainActor
    enum ProtectionCheck {
        static func checkAds(_ model: AppModel, check: (Bool, String) throws -> Void) async throws {
            func pause(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }
            model.settings.blockAds = true
            let browser = BrowserController(model: model)
            defer { browser.dispose() }
            browser.webView.loadHTMLString(
                "<html><body><div id='ad' class='advertisement'>Ad</div><button id='normal'>Pause music</button></body></html>",
                baseURL: URL(string: "http://127.0.0.1:19244"))
            for _ in 0..<60 {
                try await pause(0.1)
                if (try? await browser.webView.evaluateJavaScript("!!document.querySelector('#ad')")) as? Bool
                    == true
                {
                    break
                }
            }
            let hidden =
                try await browser.webView.evaluateJavaScript(
                    "getComputedStyle(document.querySelector('#ad')).display==='none' && getComputedStyle(document.querySelector('#normal')).display!=='none'"
                ) as? Bool
            try check(
                hidden == true && model.adBlockingError == nil,
                "Bundled native rules compile and hide ads before first page finishes while preserving controls")
            let initialScripts = browser.webView.configuration.userContentController.userScripts.map(\.source)
            model.settings.blockAds = false
            await browser.configureAdBlocking()
            browser.webView.loadHTMLString(
                "<html><body><div id='ad' class='advertisement'>Ad</div></body></html>",
                baseURL: URL(string: "http://127.0.0.1:19244"))
            try await pause(1)
            try check(
                try await browser.webView.evaluateJavaScript(
                    "getComputedStyle(document.querySelector('#ad')).display!=='none'") as? Bool == true,
                "Disabling filtering restores normal page content after reload")
            model.settings.blockAds = true
            await browser.configureAdBlocking()
            browser.webView.loadHTMLString(
                "<html><body><div id='ad' class='advertisement'>Ad</div></body></html>",
                baseURL: URL(string: "http://127.0.0.1:19244"))
            try await pause(1)
            try check(
                try await browser.webView.evaluateJavaScript(
                    "getComputedStyle(document.querySelector('#ad')).display==='none'") as? Bool == true,
                "Re-enabling filtering restores native ad hiding")
            try check(
                browser.webView.configuration.userContentController.userScripts.map(\.source) == initialScripts,
                "Toggling protection does not duplicate browser scripts")

            let fixture = """
                <div id="banner" class="advertisement">Ad</div>
                <div class="html5-video-player"><button class="ytp-skip-ad-button" onclick="wrong++">Other player</button></div>
                <div id="player" class="html5-video-player">
                  <video></video><video id="adVideo"></video>
                  <a class="ytp-skip-ad-button" href="#" onclick="wrong++">Visit</a>
                  <button class="ytp-skip-ad-button" aria-disabled="true" onclick="wrong++">Countdown</button>
                  <button class="ytp-skip-ad-button-modern" onclick="skips++">Skip</button>
                </div>
                <iframe srcdoc="<p>Embedded page</p>"></iframe>
                <script>
                  window.skips=0; window.wrong=0; window.adPaused=true;
                  Object.defineProperty(adVideo,'paused',{get:()=>adPaused});
                </script>
                """
            // The reserved .invalid domain never serves a real page.
            let handoff = try HandoffSource(taskID: UUID(), destination: URL(string: "https://fixture.invalid")!, model: model)
            guard let original = handoff.webView else { throw AppError.message("Missing source view") }
            model.handoffSource = handoff
            defer { model.handoffSource = nil }
            for web in [browser.webView, original] {
                web.loadHTMLString(fixture, baseURL: URL(string: "https://www.youtube.com/"))
                for _ in 0..<60 {
                    if (try? await web.evaluateJavaScript("document.readyState==='complete' && window.skips===0")) as? Bool == true { break }
                    try await pause(0.1)
                }
                func matches(_ expression: String) async throws -> Bool {
                    try await web.evaluateJavaScript(expression) as? Bool == true
                }
                try check(try await matches("getComputedStyle(banner).display==='none' && !window.__orvletAds.isAd() && !!frames[0].__orvletAds"),
                          "Native filtering and embedded helper are installed on first load")
                _ = try await web.evaluateJavaScript("player.classList.add('ad-showing')")
                try await pause(0.4)
                try check(try await matches("window.__orvletAds.isAd() && skips===0 && wrong===0"),
                          "Paused advertisement stays paused")
                _ = try await web.evaluateJavaScript("adPaused=false")
                try await pause(1.4)
                try check(try await matches("skips>0 && wrong===0"),
                          "Playing ad skips despite paused first video and unrelated controls")
            }
            model.settings.blockAds = false
            try await pause(0.3)
            _ = try await original.evaluateJavaScript("skips=0;true")
            try await pause(1.8)
            try check(try await original.evaluateJavaScript("skips===0 && wrong===0") as? Bool == true,
                      "Disabling filtering stops the open source helper")
            model.settings.blockAds = true
            try await pause(1.4)
            try check(try await original.evaluateJavaScript("skips>0 && wrong===0") as? Bool == true,
                      "Re-enabling filtering resumes the open source helper")
        }

        static func run(_ model: AppModel, delegate: AppDelegate) async {
            model.isLiveTest = true
            model.persistHistory = false
            model.settings.autoAdapt = false
            model.settings.reduceMotion = true
            model.settings.expandOnHover = false
            var checks: [String] = []
            func check(_ value: Bool, _ name: String) throws {
                guard value else { throw AppError.message(name) }
                checks.append(name)
            }
            func pause(_ seconds: Double = 0.4) async throws { try await Task.sleep(for: .seconds(seconds)) }
            do {
                let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
                try check(
                    old.blockAds && old.inactiveStackOpacity == 0.55,
                    "Existing preferences gain enabled blocking and 55% idle opacity")
                model.settings.inactiveStackOpacity = 0.4
                let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(model.settings))
                try check(restored.inactiveStackOpacity == 0.4, "Opacity survives settings encoding")
                _ = try model.startTimer(seconds: 600, title: "Quiet timer")
                model.collapse()
                model.selectChat(false, restoreFocus: false)
                // Keep real pointer events outside the fixture while testing synthetic attention states.
                let bounds = delegate.panel.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
                let pointer = NSEvent.mouseLocation
                delegate.panel.moveInteraction(true)
                delegate.panel.setFrameOrigin(
                    NSPoint(
                        x: pointer.x < bounds.midX ? bounds.maxX - delegate.panel.frame.width - 24 : bounds.minX + 24,
                        y: pointer.y < bounds.midY ? bounds.maxY - delegate.panel.frame.height - 24 : bounds.minY + 24))
                delegate.panel.moveInteraction(false)
                model.pointerChanged(false)
                model.stackHasKeyboardFocus = false
                try await pause(3.4)
                try check(
                    model.stackDimmed && abs(delegate.panel.alphaValue - 0.4) < 0.01,
                    "Unattended stack applies configured alpha to the entire native window")
                model.pointerChanged(true)
                try await pause()
                try check(delegate.panel.alphaValue == 1, "Pointer entry restores full opacity")
                model.pointerChanged(false)
                model.menuTracking = true
                try await pause(3.2)
                try check(!model.stackDimmed, "Context menu interaction prevents fading")
                model.menuTracking = false
                model.selectChat(true)
                try await pause(3.2)
                try check(
                    delegate.panel.alphaValue == 1 && delegate.commandPanel?.alphaValue == 1,
                    "Independent command input keeps both interfaces readable")
                model.selectChat(false, restoreFocus: false)
                model.taskShelfVisible = true
                try await pause(3.2)
                try check(delegate.panel.alphaValue == 1, "Expanded task list stays fully readable")
                model.taskShelfVisible = false
                model.stackHasKeyboardFocus = true
                try await pause(3.2)
                try check(!model.stackDimmed, "Keyboard focus prevents fading")
                model.stackHasKeyboardFocus = false
                model.pointerChanged(false)
                model.settings.inactiveStackOpacity = 1
                try await pause(3.4)
                try check(
                    model.stackDimmed && delegate.panel.alphaValue == 1,
                    "100% setting keeps unattended stack opaque (dimmed=\(model.stackDimmed), alpha=\(delegate.panel.alphaValue), pointer=\(model.pointerInside), key=\(model.stackHasKeyboardFocus))"
                )
                model.settings.inactiveStackOpacity = 0.55
                try await pause()
                try check(
                    abs(delegate.panel.alphaValue - 0.55) < 0.01,
                    "Changing opacity updates an already idle window immediately")

                try await checkAds(model, check: check)
                delegate.showSettings()
                try await pause()
                if let settings = delegate.settingsWindow {
                    try await SideScreenCheck.snapshot(settings, path: "/tmp/orvlet-protection-settings.png")
                }
                try JSONSerialization.data(
                    withJSONObject: [
                        "ok": true, "checks": checks,
                        "scope": "Local WebKit fixtures; no claim of universal YouTube ad removal",
                    ], options: .prettyPrinted
                ).write(to: URL(fileURLWithPath: "/tmp/orvlet-protection-checks.json"))
                exit(0)
            } catch {
                try? JSONSerialization.data(
                    withJSONObject: ["ok": false, "checks": checks, "error": error.localizedDescription],
                    options: .prettyPrinted
                ).write(to: URL(fileURLWithPath: "/tmp/orvlet-protection-checks.json"))
                exit(1)
            }
        }
    }
#endif
