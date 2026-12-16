import AppKit
import WebKit

extension AgentController {
    struct ReviewedPage {
        let browser:UUID
        let generation:Int
        let revision:Int
        let viewport:String
    }

    var canReviewPage:Bool {
        nativeRequestActive && requestConnection?.endpoint.vision == true &&
            model.requestPageID != nil && !model.externalBrowser && focusedEditID == nil
    }

    func reviewPage(revision:Int) async throws -> [String:Any] {
        let page = model.browser
        let generation = page.navigationGeneration
        guard let address = page.currentURL, let recipient = requestConnection, canReviewPage, page.id == model.requestPageID,
              page.systemPage == nil, !page.disposed, !page.loading else { throw PipelineFailure.targetUnavailable }
        func current() -> Bool {
            self.canReviewPage && self.requestConnection?.endpoint == recipient.endpoint &&
                self.requestConnection?.keyAccount == recipient.keyAccount && revision == self.steeringRevision && self.model.browser === page &&
                page.id == self.model.requestPageID && !page.disposed && !page.loading &&
                page.generationMatches(generation, address:address)
        }
        let script = "JSON.stringify([location.href,innerWidth,innerHeight,scrollX,scrollY])"
        guard let viewport = try await page.webView.evaluateJavaScript(script) as? String,
              let metrics = try JSONSerialization.jsonObject(with:Data(viewport.utf8)) as? [Any], metrics.count == 5,
              current() else { throw PipelineFailure.targetUnavailable }
        let encoded = try await page.screenshot()
        guard current(), let bytes = Data(base64Encoded:encoded), let image = NSImage(data:bytes),
              try await page.webView.evaluateJavaScript(script) as? String == viewport else { throw CancellationError() }
        let destination = [recipient.endpoint.completionURL?.host,recipient.endpoint.model].compactMap { $0 }.joined(separator:" · ")
        let approval = OperationReview("Page image",impact:.sensitive,target:page.id.uuidString,
                                       operation:"Share visible page",payload:bytes)
        try await approval.authorize(model,alert:{
            let alert = NSAlert()
            alert.messageText = self.model.userText("把这张网页截图发送给模型？","Send this page image to the model?")
            alert.informativeText = (address.host ?? "") + " → " + destination
            let preview = NSImageView(frame:NSRect(x:0,y:0,width:420,height:260))
            preview.image = image
            preview.imageScaling = .scaleProportionallyUpOrDown
            alert.accessoryView = preview
            alert.addButton(withTitle:self.model.userText("取消","Cancel"))
            alert.addButton(withTitle:self.model.userText("仅发送这张","Send This Image"))
            return alert
        },current:current)
        guard current(), try await page.webView.evaluateJavaScript(script) as? String == viewport, current() else {
            throw CancellationError()
        }
        reviewedPage = ReviewedPage(browser:page.id,generation:generation,revision:revision,viewport:viewport)
        return ["image":encoded,"width":metrics[1],"height":metrics[2],"untrusted":true]
    }

    func checkedPointer(_ args:[String:Any]) throws -> [String:Any] {
        guard let action = args["action"] as? String, action == "pointer" || action == "click" else { return args }
        var input = args
        let bound = !(args["id"] as? String ?? "").isEmpty || (args["name"] is String && args["role"] is String)
        let relative = args["relative"] as? Bool == true
        let x = (args["x"] as? NSNumber)?.doubleValue
        let y = (args["y"] as? NSNumber)?.doubleValue
        if relative {
            guard action == "pointer", bound, let x, let y, (0...1).contains(x), (0...1).contains(y) else {
                throw ToolArgumentError(path:"$.relative",issue:"Use normalized x,y on an observed pointer control.")
            }
        } else if x != nil || y != nil || !bound {
            guard let x, let y, let page = reviewedPage, model.requestPageID == page.browser,
                  model.browser.id == page.browser, page.generation == model.browser.navigationGeneration,
                  page.revision == steeringRevision, canReviewPage,
                  let values = try JSONSerialization.jsonObject(with:Data(page.viewport.utf8)) as? [Any], values.count == 5,
                  let width = values[1] as? Double, let height = values[2] as? Double,
                  x >= 0, x < width, y >= 0, y < height else {
                throw ToolArgumentError(path:"$.x",issue:"Inspect a control first. Absolute coordinates need an approved screenshot of this page.")
            }
            input["expectedViewport"] = page.viewport
        }
        if action == "pointer" {
            let owner = executionLedger.conflictScope.uuidString
            if pointerBrowser !== model.browser || pointerOwner != owner { releasePointer() }
            pointerBrowser = model.browser
            pointerOwner = owner
            input["gestureOwner"] = owner
        }
        return input
    }

    private func releasePointer() {
        if let page = pointerBrowser, !page.disposed, page.systemPage == nil, let owner = pointerOwner {
            page.webView.evaluateJavaScript("window.__orvlet?.releasePointer?.(\(JSONText.encode(owner)))",completionHandler:nil)
        }
        pointerBrowser = nil
        pointerOwner = nil
    }

    func endPageInteraction() {
        reviewedPage = nil
        releasePointer()
    }
}

private extension BrowserController {
    func generationMatches(_ generation:Int,address:URL) -> Bool {
        systemPage == nil && generation == navigationGeneration && currentURL == address
    }
}
