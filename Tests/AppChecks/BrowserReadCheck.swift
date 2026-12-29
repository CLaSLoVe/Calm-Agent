#if DEBUG
    import Foundation
    import WebKit

    @MainActor
    enum BrowserReadCheck {
        static func run(_ model: AppModel) async throws -> [String] {
            let browser = BrowserController(model: model)
            browser.setUserPlaybackPaused(true)
            defer { browser.dispose() }
            await browser.configureAdBlocking()
            // Fail if targeted reading accidentally calls the full-page extractor.
            browser.webView.configuration.userContentController.addUserScript(WKUserScript(
                source: "window.__orvlet.observe = () => { throw Error('Unexpected full-page scan'); };",
                injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            var checks: [String] = []
            for expected in ["first", "second"] {
                let result: String = try await browser.navigateReading(
                    to: "http://127.0.0.1:19244/deferred-reading?" + expected,
                    script: "document.querySelector('#reading')?.textContent || null"
                ) { $0 as? String }
                guard result == expected else { throw AppError.message("Reading returned the previous document") }
                let ready = try await browser.webView.evaluateJavaScript("document.readyState") as? String
                guard ready == "interactive" else { throw AppError.message("Reading waited for irrelevant slow resources") }
                checks.append("Targeted read waits for fresh requested data, without scanning or loading unrelated resources")
            }
            var timedOut = false
            do {
                let _: String = try await browser.navigateReading(
                    to: "http://127.0.0.1:19244/deferred-reading", script: "null", timeout: 0.5
                ) { $0 as? String }
            } catch is PageReadUnavailable { timedOut = true }
            guard timedOut else { throw AppError.message("Missing page data was accepted") }
            checks.append("Unavailable projected data has a bounded failure, not a fabricated result")
            // A self-contained read must work even when the document-end bridge
            // isn't available. Only the requested, successfully loaded page counts.
            browser.webView.configuration.userContentController.addUserScript(WKUserScript(
                source: "delete window.__orvlet", injectionTime: .atDocumentEnd, forMainFrameOnly: true))
            let first = "http://127.0.0.1:19244/deferred-reading?first"
            let script = "document.querySelector('#reading')?.textContent || null"
            let value: String = try await browser.navigateReading(to:first, script:script, requiresBridge:false,
                                                                   timeout:3) { $0 as? String }
            guard value == "first" else { throw AppError.message("Could not read a document without the bridge") }
            checks.append("A document can supply its own data before the bridge is available")
            do {
                let _: String = try await browser.navigateReading(
                    to:"http://127.0.0.1:19244/blocked-source", script:"document.body?.textContent",
                    requiresBridge:false, timeout:3) { $0 as? String }
                throw AppError.message("The error page was accepted as source data")
            } catch is PageReadUnavailable {
                guard browser.sourceAccessIssue != nil else { throw PipelineFailure.execution }
                checks.append("A denied navigation cannot masquerade as a successful read")
            }
            var replaced = false
            do {
                let _: String = try await browser.navigateReading(to:first, script:script, requiresBridge:false, timeout:3) { data in
                    if data as? String == "first", !replaced {
                        replaced = true
                        browser.webView.loadHTMLString("<output id='reading'>replacement</output>", baseURL:nil)
                        return nil
                    }
                    return data as? String
                }
                throw AppError.message("The first read accepted a different navigation")
            } catch is CancellationError {
                guard replaced else { throw PipelineFailure.execution }
                checks.append("Replacing a page cancels the outstanding read without accepting the replacement")
            }
            return checks
        }
    }
#endif
