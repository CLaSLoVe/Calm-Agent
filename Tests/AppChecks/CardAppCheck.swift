#if DEBUG
import WebKit
import AVFoundation
import SwiftUI

@MainActor
enum CardAppCheck {
    static func previewButton(_ id: String, in view: NSView) -> NSButton? {
        view.layoutSubtreeIfNeeded()
        if let button = view as? NSButton, button.accessibilityIdentifier() == id,
           !button.isHiddenOrHasHiddenAncestor, button.isEnabled { return button }
        return view.subviews.lazy.compactMap { previewButton(id,in:$0) }.first
    }

    static func confirmation(_ view: NSView) -> NSButton? {
        previewButton("device-confirm",in:view)
    }

    static func sampleFrame() throws -> (CGImage, Data) {
        guard let frame = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:48,pixelsHigh:24,bitsPerSample:8,
                samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
              let context = NSGraphicsContext(bitmapImageRep:frame)?.cgContext else { throw PipelineFailure.presentation }
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x:0,y:0,width:24,height:24))
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(x:24,y:0,width:24,height:24))
        guard let pixels = frame.cgImage, let png = frame.representation(using:.png,properties:[:]) else {
            throw PipelineFailure.presentation
        }
        return (pixels,png)
    }

    static func checkImage(_ preview: ProjectPreview, mirrored: Bool, model: AppModel, id: UUID) throws {
        preview.layoutSubtreeIfNeeded()
        let w = Int(preview.bounds.width), h = Int(preview.bounds.height)
        guard let shot = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:w,pixelsHigh:h,bitsPerSample:8,
                  samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
              let ctx = NSGraphicsContext(bitmapImageRep:shot)?.cgContext, let layer = preview.layer else {
            throw PipelineFailure.presentation
        }
        layer.render(in:ctx)
        let d = min(w / 4, (h - 46) / 2)
        let path = mirrored ? "/tmp/orvlet-device-reversed.png" : "/tmp/orvlet-device-direct.png"
        try shot.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path))
        guard d > 0, let left = shot.colorAt(x:w/2-d,y:h/2-23), let right = shot.colorAt(x:w/2+d,y:h/2-23),
              (mirrored ? left.blueComponent : left.redComponent) > 0.9,
              (mirrored ? right.redComponent : right.blueComponent) > 0.9,
              (mirrored ? left.redComponent : left.blueComponent) < 0.1,
              (mirrored ? right.blueComponent : right.redComponent) < 0.1,
              model.attachments(for:id,includingHistory:true).isEmpty else {
            throw AppError.message("Wrong left/right preview pixels or unintended export, mirrored=\(mirrored)")
        }
    }

    static func checkMountedPreview(_ page:WKWebView, model:AppModel, id:UUID, mirrored:Bool) async throws {
        guard model.isLiveTest, let session = page.uiDelegate as? CardAppSession else { throw PipelineFailure.presentation }
        session.testFrame = try sampleFrame().0
        defer { session.testFrame = nil }
        try await CardAppProbe.click(page,"button[data-device-preview]")
        try await GoalProtocolCheck.waitFor { session.preview?.running == true }
        guard let preview = session.preview, confirmation(preview) == nil else { throw PipelineFailure.presentation }
        defer { preview.dismiss() }
        try checkImage(preview,mirrored:mirrored,model:model,id:id)
    }

    static func checkStill(_ preview: ProjectPreview, mirrored: Bool, model: AppModel, id: UUID) async throws {
        guard let shutter = previewButton("device-shutter",in:preview), !shutter.visibleRect.isEmpty else {
            throw AppError.message("Authorized camera has a live picture but no usable shutter")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at:file) }
        shutter.performClick(nil)
        try await GoalProtocolCheck.waitFor { previewButton("device-save",in:preview) != nil }
        guard let save = previewButton("device-save",in:preview), preview.bounds.contains(save.convert(save.bounds,to:preview)) else {
            throw AppError.message("Photo review clips Save")
        }
        try checkImage(preview,mirrored:mirrored,model:model,id:id)
        save.performClick(nil)
        guard !FileManager.default.fileExists(atPath:file.path), previewButton("device-save",in:preview) != nil else {
            throw AppError.message("Cancelling Save discarded the still")
        }
        shutter.performClick(nil)
        guard previewButton("device-save",in:preview) == nil else { throw AppError.message("Retake kept stale output") }
        shutter.performClick(nil)
        try await GoalProtocolCheck.waitFor { previewButton("device-save",in:preview) != nil }
        preview.simulatedDestination = file
        save.performClick(nil)
        let bytes = try Data(contentsOf:file)
        guard bytes.starts(with:[0xff,0xd8]), let photo = NSBitmapImageRep(data:bytes), photo.pixelsWide == 48, photo.pixelsHigh == 24,
              let left = photo.colorAt(x:8,y:12), let right = photo.colorAt(x:40,y:12),
              (mirrored ? left.blueComponent : left.redComponent) > 0.85,
              (mirrored ? right.redComponent : right.blueComponent) > 0.85,
              model.attachments(for:id,includingHistory:true).isEmpty else { throw AppError.message("Saved JPEG differs from preview or escaped into task history") }
    }

    static func checkCapture(_ name:String, ext:String, page:WKWebView, session:CardAppSession, model:AppModel, id:UUID) async throws {
        let selector = ext == "png" ? "capture-image" : "capture-start"
        _ = try await page.evaluateJavaScript("document.querySelector('button').dataset.devicePreview='" + name + "';document.querySelector('button').click();true")
        try await Task.sleep(for:.milliseconds(80))
        guard session.capturePanel?.superview == nil else { throw AppError.message("Synthetic input opened a recording panel") }
        try await CardAppProbe.click(page,"button")
        try await GoalProtocolCheck.waitFor { session.capturePanel?.superview != nil }
        guard let panel = session.capturePanel, session.preview?.superview == nil,
              let start = previewButton(selector,in:panel), !start.visibleRect.isEmpty else {
            throw AppError.message("Missing native capture action " + ext)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at:url) }
        if name == "screen" {
            panel.simulatePickerCancellation = true
            start.performClick(nil)
            guard previewButton("capture-save",in:panel) == nil else { throw AppError.message("Cancelled picker returned content") }
            panel.simulatePickerCancellation = false
            panel.syntheticImage = try sampleFrame().0
        } else {
            model.testMicrophoneReadiness = .blocked
            start.performClick(nil)
            try await GoalProtocolCheck.waitFor { start.isEnabled }
            guard previewButton("capture-save",in:panel) == nil else { throw AppError.message("Denied microphone produced audio") }
            model.testMicrophoneReadiness = .permissionNeeded
        }
        start.performClick(nil)
        if ext != "png" {
            try await GoalProtocolCheck.waitFor { start.isEnabled }
            try await Task.sleep(for:.milliseconds(150))
            start.performClick(nil)
        }
        try await GoalProtocolCheck.waitFor { previewButton("capture-save",in:panel) != nil }
        guard let save = previewButton("capture-save",in:panel), panel.bounds.contains(save.convert(save.bounds,to:panel)) else {
            throw AppError.message("Inaccessible Save for " + ext)
        }
        if ext != "png" {
            guard let play = previewButton("capture-play",in:panel), !play.visibleRect.isEmpty else {
                throw AppError.message("No visible playback control for " + ext)
            }
            play.performClick(nil)
            try await GoalProtocolCheck.waitFor { panel.playbackTime > 0 }
        }
        if let bitmap = panel.bitmapImageRepForCachingDisplay(in:panel.bounds) {
            panel.cacheDisplay(in:panel.bounds,to:bitmap)
            try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:"/tmp/orvlet-record-" + ext + ".png"))
        }
        save.performClick(nil)
        panel.simulatedDestination = url
        save.performClick(nil)
        let saved = try Data(contentsOf:url)
        if ext == "png" {
            guard let image = NSBitmapImageRep(data:saved), image.pixelsWide == 48, image.colorAt(x:8,y:8)?.redComponent ?? 0 > 0.9 else {
                throw AppError.message("Screen still did not match selected pixels")
            }
        } else {
            let asset = AVURLAsset(url:url)
            let tracks = try await asset.loadTracks(withMediaType:ext == "mov" ? .video : .audio)
            guard !tracks.isEmpty, try await asset.load(.duration).seconds > 0 else { throw AppError.message("Empty recording " + ext) }
        }
        panel.dismiss()
        try Data("newer".utf8).write(to:url)
        save.performClick(nil)
        guard try Data(contentsOf:url) == Data("newer".utf8), model.attachments(for:id,includingHistory:true).isEmpty else {
            throw AppError.message("Stale capture wrote or shared private content")
        }
    }

    static func checkSystemAccess() async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        model.settings = AppSettings()
        let originalAgents = model.settings.allowAgents
        let originalComputerUse = model.computerUseEnabled
        model.simulatedCameraStatus = .permissionNeeded
        model.testMicrophoneReadiness = .permissionNeeded
        let panel = NSPanel(contentRect:NSRect(x:-18000,y:-18000,width:530,height:1760),
                            styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let host = NSHostingView(rootView:FeatureCenter(model:model,review:{}).padding().background(Color(nsColor:.windowBackgroundColor)))
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        func press(_ id: String) throws {
            host.layoutSubtreeIfNeeded()
            let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let button = DebugHarness.accessibleElement(id,in:host), button.responds(to:action) else {
                throw AppError.message("Missing permission control " + id)
            }
            _ = button.perform(action)
        }
        try await Task.sleep(for:.milliseconds(150))
        try press("system-access-details")
        try await Task.sleep(for:.milliseconds(350))
        try await SideScreenCheck.snapshot(panel,path:"/tmp/orvlet-full-permissions.png")
        guard model.cameraStatus == .permissionNeeded, model.microphoneReadiness == .permissionNeeded else {
            throw AppError.message("Viewing permissions triggered a prompt")
        }
        try press("request-all-permissions")
        try await GoalProtocolCheck.waitFor {
            model.cameraStatus == .systemAuthorized && model.microphoneReadiness == .ready && model.calendarReadiness == .ready
        }
        guard MacPrivacy.allCases.allSatisfy({ $0.info.route == .prompt ? $0.state(model) == .ready : $0.state(model) == .unchecked }) else {
            throw AppError.message("Permission batch omitted a request or claimed access it could not grant")
        }
        model.simulatedPrivacy[.contacts] = .blocked
        model.simulatedCameraStatus = .denied
        await model.featureCatalog.requestAllPermissions(in:model)
        guard MacPrivacy.contacts.state(model) == .blocked else { throw AppError.message("Denied address book reported as available") }
        guard model.cameraStatus == .denied else { throw AppError.message("Requesting permissions bypassed denial") }
        guard model.settings.allowAgents == originalAgents, model.computerUseEnabled == originalComputerUse else {
            throw AppError.message("Permission request changed an unrelated service")
        }
    }

    static func deviceAccess() async throws -> [String] {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        let id = UUID()
        defer {
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        model.isLiveTest = true
        model.simulatedCameraStatus = .permissionNeeded
        let run = RequestRun(model:model)
        run.context = TaskRequestContext(input:"Inspect local display and power",receivedAt:.now,startPolicy:.taskFirst)
        let (catalog,screen) = try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.nativeRequestActive = true
            agent.currentRequest = "Inspect local display and power"
            let list = try await agent.execute("device_capabilities",["operation":"list"])
            let screen = try await agent.execute("device_capabilities",["operation":"read","id":"display"])
            let power = try await agent.execute("device_capabilities",["operation":"read","id":"power"])
            if power["status"] as? String == "available" {
                guard let value = (power["values"] as? [String:Any])?["charge"] as? Double, (0...100).contains(value)
                else { throw AppError.message("Invalid battery reading") }
            }
            return (list,screen)
        }
        for (name, action) in [("microphone","record_audio"),("screen","screenshot"),("screen","record_screen")] {
            let info = try DeviceCapability.execute(["operation":"read","id":name],model:model)
            guard (info["nativeActions"] as? [String])?.contains(action) == true else {
                throw AppError.message("No native capture route for " + action)
            }
        }
        let unknown = try DeviceCapability.execute(["operation":"read","id":"missing_sensor"],model:model)
        guard let entries = catalog["capabilities"] as? [[String:Any]],
              let permissions = catalog["permissions"] as? [[String:Any]],
              permissions.compactMap({$0["id"] as? String}) == model.featureCatalog.permissions.map({$0.rawValue}) + MacPrivacy.allCases.map({$0.rawValue}),
              Set(permissions.compactMap({$0["id"] as? String})).isSuperset(of:["camera","microphone","calendar","automation","accessibility"]),
              entries.first(where:{$0["id"] as? String == "camera"})?["nativeActions"] as? [String] == ["capture_photo","retake","save_photo"],
              entries.count == DeviceCapability.allCases.count, entries.allSatisfy({ $0["values"] == nil }),
              (screen["values"] as? [String:Any])?["width"] as? CGFloat == NSScreen.main?.frame.width,
              unknown["status"] as? String == "not_exposed", unknown["values"] == nil,
              !model.featureCatalog.everyday.flatMap({$0.permissions}).contains(.camera),
              model.cameraStatus == .permissionNeeded else { throw AppError.message("Device discovery changed access or returned an incorrect measurement") }
        var declarative: [String:Any] = ["app":["html":"<button data-copy='Q-019'>Copy accession</button>",
            "checks":[["selector":"button","copied":"Q-019"]]] as [String:Any]]
        try CardProgram.expand(&declarative)
        let markup = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:declarative["markup"] as Any))
        try await CardAppProbe.verify(TaskSurface(title:"Archive",markup:markup,fields:[],actions:[],state:[:]))
        var label = CardProgram(html:"<p>38 km</p><input readonly value='S17'>",script:"",valueKey:"distance",
                                checks:[.init(selector:"p",visibleText:"38 km")])
        func verifyLabel() async throws {
            try await CardAppProbe.verify(TaskSurface(title:"Route",markup:try label.markup(),fields:[],actions:[],state:["distance":"38"]))
        }
        try await verifyLabel()
        label.html += "<button>Change</button>"
        do {
            try await verifyLabel()
            throw AppError.message("Untested active control passed as a read-only display")
        } catch let issue as ToolArgumentError where issue.checkFailure == .coverage {}
        let app = CardProgram(html:"<button data-device-preview='camera' data-preview-transform='scaleX(-1)'>Preview</button><output></output>",
            script:"""
            window.sample = async () => {
              const reading = await device.read('thermal');
              document.querySelector('output').textContent = reading.values?.pressure ?? reading.status;
            };
            """,valueKey:"value",checks:[.init(selector:"button")])
        let card = TaskSurface(title:"Field notebook", markup:try app.markup(), fields:[], actions:[], state:["value":"Ready"])
        try await CardAppProbe.verify(card)
        try model.commitTaskSurface(card,id:id,ticket:nil)
        guard model.selectTask(id,expanded:true) else { throw PipelineFailure.presentation }
        try await GoalProtocolCheck.waitFor { model.projectMounts.allObjects.contains { $0.id == id && $0.ready() } }
        guard let page = model.projectMounts.allObjects.first(where: { $0.id == id && $0.ready() })?.view as? WKWebView,
              let session = page.uiDelegate as? CardAppSession else { throw PipelineFailure.presentation }
        let pressure = try await page.callAsyncJavaScript("await window.sample();return document.querySelector('output').textContent",
                                                         arguments:[:],in:nil,contentWorld:.page) as? String
        guard let pressure, ["nominal","fair","serious","critical"].contains(pressure) else { throw AppError.message("Missing real thermal measurement in WebKit") }
        _ = try await page.evaluateJavaScript("document.querySelector('button').click()")
        try await Task.sleep(for:.milliseconds(100))
        guard session.preview == nil else { throw AppError.message("A synthetic click requested the camera") }
        model.preferences.set("ask",forKey:OperationReview.modeKey)
        try await CardAppProbe.click(page,"button")
        try await GoalProtocolCheck.waitFor { session.preview?.superview != nil }
        guard let cancelled = session.preview, let stale = confirmation(cancelled) else { throw PipelineFailure.presentation }
        cancelled.dismiss()
        stale.performClick(nil)
        try await Task.sleep(for:.milliseconds(100))
        var failures = [String]()
        if model.cameraStatus != .permissionNeeded || cancelled.running { failures.append("Dismissed consent requested camera access") }
        model.simulatedCameraStatus = .noHardware
        try await CardAppProbe.click(page,"button")
        try await GoalProtocolCheck.waitFor { session.preview?.superview != nil }
        guard let absent = session.preview, !absent.running else { throw PipelineFailure.presentation }
        confirmation(absent)?.performClick(nil)
        guard !absent.running && model.cameraStatus == .noHardware else { throw AppError.message("Unavailable camera started") }
        absent.dismiss()
        model.simulatedCameraStatus = .permissionNeeded
        try await CardAppProbe.click(page,"button")
        try await GoalProtocolCheck.waitFor { session.preview?.superview != nil }
        guard let preview = session.preview, !preview.running, model.cameraStatus == .permissionNeeded,
              let allow = confirmation(preview) else {
            throw AppError.message("Ask Every Time did not offer camera confirmation")
        }
        preview.layoutSubtreeIfNeeded()
        guard !allow.visibleRect.isEmpty, preview.bounds.contains(allow.convert(allow.bounds,to:preview)),
              let bitmap = preview.bitmapImageRepForCachingDisplay(in:preview.bounds) else {
            throw AppError.message("The permission control is clipped")
        }
        preview.cacheDisplay(in:preview.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:"/tmp/orvlet-device-consent.png"))
        let (pixels,png) = try sampleFrame()
        preview.simulatedFrame = pixels
        allow.performClick(nil)
        try await GoalProtocolCheck.waitFor { preview.running }
        try checkImage(preview, mirrored:true, model:model, id:id)
        try await checkStill(preview,mirrored:true,model:model,id:id)
        model.simulatedCameraStatus = .denied
        preview.checkAccess()
        guard !preview.running, preview.layer?.contents == nil, SystemAccess.camera.state(in:model) == .blocked else { throw AppError.message("Preview survived camera revocation") }
        preview.dismiss()
        model.preferences.set("automatic",forKey:OperationReview.modeKey)
        model.simulatedCameraStatus = .permissionNeeded
        try await checkMountedPreview(page,model:model,id:id,mirrored:true)
        guard model.cameraStatus == .systemAuthorized else { throw PipelineFailure.execution }
        try await checkMountedPreview(page,model:model,id:id,mirrored:true)
        for (name,ext) in [("microphone","m4a"),("screen","png"),("screen","mov")] {
            try await checkCapture(name,ext:ext,page:page,session:session,model:model,id:id)
        }
        model.simulatedCameraStatus = .systemAuthorized
        _ = try await page.evaluateJavaScript("document.querySelector('button').removeAttribute('data-device-preview'); document.querySelector('button').onclick=()=>navigator.mediaDevices.getUserMedia({video:true,audio:false}).catch(()=>{});true")
        try await CardAppProbe.click(page,"button")
        try await GoalProtocolCheck.waitFor { session.preview?.superview != nil }
        guard let next = session.preview, next !== preview, !next.running,
              let consent = confirmation(next) else {
            throw AppError.message("An unbound media request bypassed the native review")
        }
        next.simulatedFrame = pixels
        consent.performClick(nil)
        try await GoalProtocolCheck.waitFor { next.running }
        try checkImage(next, mirrored:false, model:model, id:id)
        try await checkStill(next,mirrored:false,model:model,id:id)
        model.collapse()
        try await GoalProtocolCheck.waitFor { !next.running && next.superview == nil }
        try await checkSystemAccess()
        try clipboardContinuity(model, png:png, failures:&failures)
        try await interleavedCopies(failures:&failures)
        guard failures.isEmpty else { throw AppError.message(failures.joined(separator:" / ")) }
        return ["Host discovery exposes supported measurements and distinguishes unknown operations without granting access",
                "Dismissed consent cannot request access. A missing device stays offline and a new request can proceed",
                "Same-name clipboard queues preserve identity, ignore stale sessions and protect newer contents on return and reopen",
                "A delayed copy succeeds alone and cannot overwrite a later copy from a second WebKit card",
                "A mounted WebKit card reads real thermal pressure, and display dimensions match the host",
                "One bound click renders the simulated frame with or without prior system permission. Unbound requests still require review",
                "Opening permission details is passive. Explicit setup covers daily and advanced access without enabling external services",
                "Trusted microphone and screen controls round-trip synthetic M4A, PNG and MOV. Denial, cancellation and stale saves leave no private attachment",
                "Retake and cancelled saves keep control of synthetic media. Reopened JPEG files preserve original and transformed pixels",
                "The rendered preview swaps left and right pixels on request, switches back and preserves ordinary previews",
                "Simulated camera revocation, a second request through the legacy media API and collapse release the preview"]
    }

    private static func clipboardContinuity(_ model: AppModel, png:Data, failures: inout [String]) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func place(_ text:String) throws {
            board.clearContents()
            guard board.setString(text,forType:.string) else { throw CocoaError(.fileWriteUnknown) }
        }
        var gallery = SideTask(kind:.workspace,title:"Print samples")
        model.sideTasks.append(gallery)
        try model.storeAttachments([.image(png)],to:nil)
        guard let draft = model.attachments(for:nil).first, model.copyAttachment(draft,to:board,target:nil),
              NSImage(pasteboard:board) != nil else { throw AppError.message("Draft image copy failed") }
        try model.transferAttachments([draft],from:nil,to:gallery.id)
        try place("edited after transfer")
        if model.copyAttachment(draft,to:board,target:nil) || board.string(forType:.string) != "edited after transfer" {
            failures.append("Retired draft overwrote newer clipboard contents")
        }
        guard model.copyAttachment(draft,to:board,target:gallery.id), NSImage(pasteboard:board) != nil else {
            throw AppError.message("Transferred image cannot be copied from its new owner")
        }
        gallery.hidden = true
        if let i = model.sideTasks.firstIndex(where:{ $0.id == gallery.id }) { model.sideTasks[i] = gallery }
        guard model.copyAttachment(draft,to:board,target:gallery.id), NSImage(pasteboard:board) != nil else {
            throw AppError.message("A retained history attachment cannot be copied")
        }
        var a = SideTask(kind:.workspace,title:"Collection"), b = SideTask(kind:.workspace,title:"Collection")
        a.clipboardOrder = .fifo
        b.clipboardOrder = .lifo
        model.sideTasks += [a,b]
        func entries(_ id:UUID) -> [LocalAttachment] { model.attachments(for:id,includingHistory:true) }
        try place("before")
        model.startClipboard(a.id,board:board)
        guard let first = model.clipboardSession else { throw PipelineFailure.execution }
        try place("A · 009")
        model.captureChange(first)
        model.captureChange(first)
        guard entries(a.id).count == 1, let item = entries(a.id).first else { throw PipelineFailure.execution }
        model.startClipboard(b.id,board:board)
        guard let second = model.clipboardSession else { throw PipelineFailure.execution }
        try place("B · 009")
        model.captureChange(first)
        model.captureChange(second)
        guard entries(a.id) == [item], entries(b.id).count == 1 else { throw AppError.message("Stale capture changed another queue") }
        let version = board.changeCount
        if model.copyAttachment(item,to:board,target:b.id) || board.changeCount != version {
            failures.append("Foreign attachment overwrote clipboard")
        }
        model.sideTasks[model.sideTasks.firstIndex(where:{ $0.id == a.id })!].hidden = true
        try place("newer edit")
        model.takeNext(a.id,board:board)
        if board.string(forType:.string) != "newer edit" || entries(a.id) != [item] {
            failures.append("Closed queue overwrote clipboard or consumed its item")
        }
        guard failures.isEmpty else { return }
        // The user supplies this synthetic file separately. The preview never exports its pixels.
        board.clearContents()
        guard board.setData(png,forType:.png) else { throw CocoaError(.fileWriteUnknown) }
        model.captureChange(second)
        guard entries(b.id).count == 2, let image = entries(b.id).last, image.isImage else { throw PipelineFailure.execution }
        model.takeNext(b.id,board:board)
        guard let copied = NSImage(pasteboard:board)?.tiffRepresentation.flatMap({ NSBitmapImageRep(data:$0) }),
              copied.pixelsWide == 48, copied.pixelsHigh == 24,
              let left = copied.colorAt(x:8,y:12)?.usingColorSpace(.sRGB),
              let right = copied.colorAt(x:40,y:12)?.usingColorSpace(.sRGB),
              left.redComponent > 0.9, right.blueComponent > 0.9 else { throw AppError.message("Changed image pixels") }
        model.sideTasks[model.sideTasks.firstIndex(where:{ $0.id == a.id })!].hidden = false
        model.takeNext(a.id,board:board)
        model.captureChange(second)
        guard board.string(forType:.string) == "A · 009", entries(a.id).isEmpty, entries(b.id).count == 1 else {
            throw AppError.message("Returning to a queue duplicated or lost another queue's item")
        }
        model.clipboardSession = nil
        try place("newer edit")
        let reopened = AppModel(defaults:model.preferences)
        reopened.isLiveTest = true
        defer { reopened.taskClock?.invalidate(); reopened.taskRuntime.stopAll(); reopened.browser.dispose() }
        guard reopened.clipboardSession == nil, reopened.attachments(for:b.id,includingHistory:true) == entries(b.id),
              !reopened.copyAttachment(item,to:board,target:a.id), board.string(forType:.string) == "newer edit" else {
            throw AppError.message("Reopen revived a retired clipboard action")
        }
    }

    private static func pasteText() async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model), id = UUID()
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        let app = CardProgram(html:"""
            <textarea rows="3" style="width:100%">Draft</textarea>
            <button id="paste">Paste</button><button id="item" data-paste="text">Read item</button><button id="copy">Copy</button>
            <output>Ready</output>
            """,script:"""
            const field=document.querySelector('textarea'), out=document.querySelector('output');
            document.querySelector('#paste').onclick=async()=>{
              try {field.value=await navigator.clipboard.readText();out.textContent=field.value}
              catch(e){out.textContent=e.name}
            };
            document.querySelector('#item').onclick=async()=>{
              try {
                const [item]=await navigator.clipboard.read();
                if(item.types.join()!=='text/plain') throw Error();
                field.value=await (await item.getType('text/plain')).text();
                out.textContent=field.value;
              } catch(e){out.textContent=e.name}
            };
            document.querySelector('#copy').onclick=async()=>{
              try {await navigator.clipboard.writeText(field.value);out.textContent='Copied'}
              catch(e){out.textContent=e.name}
            };
            """,checks:[.init(selector:"#paste",value:"Lab notes",text:"Lab notes",sampleFile:"notes.txt"),
                        .init(selector:"#item",value:"蓝莓 42",text:"蓝莓 42",sampleFile:"fruit.txt"),
                        .init(selector:"#copy",copied:"蓝莓 42")])
        let surface = TaskSurface(title:"Notebook",markup:try app.markup(),fields:[],actions:[],state:[:])
        try await CardAppProbe.verify(surface)
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        model.hideCommandPanel(restoreFocus:false)
        model.detachTask(id,at:NSPoint(x:-16000,y:-16000))
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:["Ready"])
        guard let session = web.uiDelegate as? CardAppSession, session.privateClipboard else { throw PipelineFailure.presentation }
        session.testClipboard = board
        var approvals = 0
        session.testPasteMenu = { menu in
            guard menu.items.count == 1, menu.items[0].isEnabled,
                  ["允许粘贴文字","Allow Text Paste"].contains(menu.items[0].title) else { return false }
            approvals += 1
            if approvals == 2 {
                board.clearContents()
                board.setString("newer value",forType:.string)
            }
            return approvals != 1
        }
        func click(_ target:String, synthetic:Bool = false) async throws -> [String] {
            _ = try await web.evaluateJavaScript("document.querySelector('output').textContent='Ready'")
            if synthetic { _ = try await web.evaluateJavaScript("document.querySelector('#paste').click()") }
            else { try await CardAppProbe.click(web,target) }
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('output').textContent!=='Ready'") as? Bool == true }
            return try await web.evaluateJavaScript("[document.querySelector('textarea').value,document.querySelector('output').textContent]") as? [String] ?? []
        }
        let denied = ["Draft","NotAllowedError"]
        board.clearContents()
        board.setString("original",forType:.string)
        guard try await click("#paste",synthetic:true) == denied, approvals == 0,
              try await click("#paste") == ["original","original"], approvals == 0 else {
            throw AppError.message("Bound text paste must fill the actual field with no extra review. Prompts: \(approvals)")
        }
        model.preferences.set("ask",forKey:OperationReview.modeKey)
        _ = try await web.evaluateJavaScript("document.querySelector('textarea').value='Draft'")
        guard try await click("#paste") == denied, approvals == 1,
              try await click("#paste") == denied, approvals == 2 else {
            throw AppError.message("A synthetic, cancelled or stale text paste reached the page")
        }
        board.clearContents()
        guard try await click("#paste") == denied, approvals == 2 else { throw AppError.message("Empty paste changed the draft") }
        let input = "蓝莓 🌊\n</textarea> 'quoted' \\math{n}\n" + String(repeating:"task-switching ",count:4700)
        board.setString(input,forType:.string)
        guard try await click("#paste") == [input,input], approvals == 3 else {
            throw AppError.message("Approved clipboard text did not reach the existing field intact")
        }
        board.clearContents()
        board.setString("Round trip",forType:.string)
        model.preferences.set("automatic",forKey:OperationReview.modeKey)
        guard try await click("#item") == ["Round trip","Round trip"], approvals == 3 else { throw PipelineFailure.execution }
        board.clearContents()
        guard try await click("#copy") == ["Round trip","Copied"], board.string(forType:.string) == "Round trip",
              model.attachments(for:id).isEmpty, model.workJobs.isEmpty else { throw PipelineFailure.execution }
        _ = try await web.evaluateJavaScript("document.querySelector('#item').dataset.paste='image';true")
        board.clearContents()
        board.setString("different",forType:.string)
        guard try await click("#item") == ["Round trip","NotAllowedError"], approvals == 3 else {
            throw AppError.message("A modified paste declaration inherited approval")
        }
    }

    private static func legacyControls() async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model), id = UUID()
        let board = NSPasteboard.withUniqueName()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer {
            try? FileManager.default.removeItem(at:file)
            board.releaseGlobally()
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        let program = CardProgram(html:"""
            <textarea>Draft</textarea><button id="a">Import</button><button id="b">Paste</button>
            <input type="file"><output>Ready</output>
            """,script:"""
            const field=document.querySelector('textarea'), out=document.querySelector('output');
            const read=()=>navigator.clipboard.readText();
            document.querySelector('#a').onclick=async()=>{
                const results=await Promise.allSettled([read(),read()]);
                field.value=results[0].value||'Blocked';
                out.textContent=results[1].status;
            };
            document.querySelector('#b').onclick=async()=>{
                try { out.textContent=await read() } catch(e) { out.textContent=e.name }
            };
            document.querySelector('input').onchange=async e=>{
                out.textContent=await e.target.files[0].text();
            };
            """,checks:[.init(selector:"output",visibleText:"Ready")])
        try model.commitTaskSurface(TaskSurface(title:"Index",markup:try program.markup(),fields:[],actions:[],state:[:]),id:id,ticket:nil)
        model.hideCommandPanel(restoreFocus:false)
        model.detachTask(id,at:NSPoint(x:-16000,y:-16000))
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:["Ready"])
        guard let session = web.uiDelegate as? CardAppSession, session.privateClipboard else { throw PipelineFailure.presentation }
        session.testClipboard = board
        var prompts = 0
        session.testPasteMenu = { _ in prompts += 1; return false }
        board.clearContents()
        board.setString("Specimen 47",forType:.string)
        func output() async throws -> String {
            try await web.evaluateJavaScript("document.querySelector('output').textContent") as? String ?? ""
        }
        try await CardAppProbe.click(web,"#a")
        try await GoalProtocolCheck.waitFor { try await output() == "rejected" }
        guard try await web.evaluateJavaScript("document.querySelector('textarea').value") as? String == "Specimen 47",
              prompts == 0 else { throw AppError.message("Old control did not fill the draft exactly once") }
        board.clearContents()
        board.setString("Keep private",forType:.string)
        try await CardAppProbe.click(web,"#b")
        try await GoalProtocolCheck.waitFor { try await output() != "rejected" }
        guard try await output() == "NotAllowedError", prompts == 0 else { throw AppError.message("An unrelated button read clipboard text") }
        try Data("From disk".utf8).write(to:file)
        var picks = 0
        session.chooseTestFiles = {
            picks += 1
            if picks == 2 { OperationReview.revoke(UUID(),defaults:model.preferences) }
            return [file]
        }
        defer { session.chooseTestFiles = nil }
        try await CardAppProbe.click(web,"input")
        try await GoalProtocolCheck.waitFor { try await output() == "From disk" }
        _ = try await web.evaluateJavaScript("document.querySelector('input').value='';true")
        try await CardAppProbe.click(web,"input")
        try await GoalProtocolCheck.waitFor { picks == 2 }
        guard try await web.evaluateJavaScript("document.querySelector('input').files.length") as? Int == 0, prompts == 0 else {
            throw AppError.message("Revoked picker selection reached the project")
        }
    }

    private static func pasteImages() async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model), id = UUID()
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        let app = CardProgram(html:"""
            <button>Paste image</button><output>Ready</output>
            <canvas width="288" height="48" style="display:block;margin-top:8px"></canvas>
            """,script:"""
            const out=document.querySelector('output'), ctx=document.querySelector('canvas').getContext('2d');
            let count=0;
            async function add(file) {
              if (file.type!=='image/png') throw Error();
              const image=new Image();
              image.src=URL.createObjectURL(file);
              await image.decode();
              URL.revokeObjectURL(image.src);
              ctx.drawImage(image,96*count,0,96,48);
              out.textContent=++count+' × '+image.width+'×'+image.height;
            }
            document.querySelector('button').onclick=async()=>{
              try {
                const [item]=await navigator.clipboard.read();
                if (item.types.join()!=='image/png') throw Error();
                await add(await item.getType('image/png'));
              } catch(e) { out.textContent=e.name }
            };
            const paste=e=>{
              const data=e.clipboardData;
              if (!data.files.length) return;
              e.preventDefault();
              if (data.getData('text/plain') || data.items.length!==1 || data.items[0].kind!=='file') throw Error();
              add(data.items[0].getAsFile());
            };
            document.addEventListener('paste',paste);
            window.disablePaste=()=>document.removeEventListener('paste',paste);
            """,checks:[.init(selector:"button",value:"data:image/png;base64," + (try sampleFrame().1.base64EncodedString()),
                               text:"1 × 48×24",sampleFile:"colors.png")])
        let surface = TaskSurface(title:"Swatches",markup:try app.markup(),fields:[],actions:[],state:[:])
        try await CardAppProbe.verify(surface)
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        model.hideCommandPanel(restoreFocus:false)
        model.detachTask(id,at:NSPoint(x:-16000,y:-16000))
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:["Ready"])
        guard let panel = web.window, let session = web.uiDelegate as? CardAppSession, session.privateClipboard else {
            throw PipelineFailure.presentation
        }
        session.testClipboard = board
        var approvals = 0
        session.testPasteMenu = { menu in
            guard menu.items.count == 1, menu.items[0].isEnabled, !menu.items[0].title.isEmpty else { return false }
            approvals += 1
            return approvals == 2
        }
        let item = NSPasteboardItem(), png = try sampleFrame().1
        item.setData(png,forType:.png)
        item.setString("private source",forType:.string)
        guard board.writeObjects([item]) else { throw PipelineFailure.execution }
        func result() async throws -> String {
            try await web.evaluateJavaScript("document.querySelector('output').innerText") as? String ?? ""
        }
        func paste() throws -> Bool {
            guard panel.makeFirstResponder(web),
                  let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:1,
                    windowNumber:panel.windowNumber,context:nil,characters:"v",charactersIgnoringModifiers:"v",
                    isARepeat:false,keyCode:9) else { throw PipelineFailure.execution }
            return launcher.handleAttachmentKey(event,from:board)
        }
        _ = try await web.evaluateJavaScript("document.querySelector('button').click()")
        try await GoalProtocolCheck.waitFor { try await result() == "NotAllowedError" }
        guard approvals == 0 else { throw AppError.message("A synthetic click reached the paste menu") }
        _ = try await web.evaluateJavaScript("document.querySelector('output').textContent='Ready'")
        model.preferences.set("ask",forKey:OperationReview.modeKey)
        try await CardAppProbe.click(web,"button")
        try await GoalProtocolCheck.waitFor { try await result() == "NotAllowedError" }
        guard approvals == 1 else { throw AppError.message("Paste cancellation was not honored") }
        model.preferences.set("automatic",forKey:OperationReview.modeKey)
        _ = try await web.evaluateJavaScript("document.querySelector('output').textContent='Ready'")
        try await CardAppProbe.click(web,"button")
        try await GoalProtocolCheck.waitFor { try await result() != "Ready" }
        let button = try await result()
        board.clearContents()
        guard let tiff = NSBitmapImageRep(data:png)?.tiffRepresentation, board.setData(tiff,forType:.tiff),
              try paste() else { throw PipelineFailure.execution }
        try await GoalProtocolCheck.waitFor { try await result() != button || !model.attachments(for:id).isEmpty }
        let key = try await result(), attachments = model.attachments(for:id).count
        guard button == "1 × 48×24", key == "2 × 48×24", attachments == 0, approvals == 1 else {
            throw AppError.message("Image paste failed. Button: \(button), Cmd+V: \(key), attachments: \(attachments)")
        }
        guard try await web.evaluateJavaScript("""
            [8,104].every(x=>{const c=document.querySelector('canvas').getContext('2d');
              return c.getImageData(x,10,1,1).data[0]>220 && c.getImageData(x+48,10,1,1).data[2]>220})
            """) as? Bool == true else { throw AppError.message("Pasted pixels differ from the copied image") }
        board.clearContents()
        board.setString("text stays in WebKit",forType:.string)
        guard try !paste() else { throw AppError.message("Image handoff swallowed text paste") }
        let snapshot = try await web.takeSnapshot(configuration:nil)
        guard let bytes = snapshot.tiffRepresentation,
              let pixels = NSBitmapImageRep(data:bytes)?.representation(using:.png,properties:[:]) else {
            throw PipelineFailure.presentation
        }
        try pixels.write(to:URL(fileURLWithPath:"/tmp/orvlet-card-paste.png"),options:.atomic)
        guard model.handleInputDrop([.image(png)],to:id,inCard:true) else { throw PipelineFailure.presentation }
        try await GoalProtocolCheck.waitFor { try await result()=="3 × 48×24" }
        let afterDrop = try await result()
        guard board.string(forType:.string)=="text stays in WebKit",model.attachments(for:id).isEmpty,
              try await web.evaluateJavaScript("""
                (()=>{const c=document.querySelector('canvas').getContext('2d');
                  return c.getImageData(200,10,1,1).data[0]>220 && c.getImageData(248,10,1,1).data[2]>220})()
                """) as? Bool == true else {
            throw AppError.message("A drop into a paste-only tool must deliver its pixels without changing the clipboard or leaving an attachment")
        }
        _ = try await web.evaluateJavaScript("window.disablePaste()")
        board.clearContents()
        guard board.setData(png,forType:.png), try paste() else { throw PipelineFailure.execution }
        board.clearContents()
        board.setString("newer content",forType:.string)
        try await GoalProtocolCheck.waitFor { model.attachmentIssue?.target == id || !model.attachments(for:id).isEmpty }
        guard model.attachments(for:id).isEmpty,model.attachmentIssue?.target == id,
              board.string(forType:.string) == "newer content", try await result() == afterDrop else {
            throw AppError.message("A declined paste must preserve the document and clipboard without creating an attachment")
        }
    }

    private static func interleavedCopies(failures: inout [String]) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let panel = ShellPanel(contentRect:NSRect(x:-18000,y:-18000,width:600,height:220),
                               styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let sessions = [CardAppSession(),CardAppSession()]
        defer { sessions.forEach { $0.invalidate() }; panel.contentView = nil; panel.orderOut(nil) }
        let app = CardProgram(html:"<button id='wait'>Delayed</button><button id='now'>Immediate</button>",script:"""
            const copy = value => {
              window.outcome='pending';
              navigator.clipboard.write([new ClipboardItem({'text/plain':value})])
                .then(()=>window.outcome='copied',()=>window.outcome='cancelled');
            };
            document.querySelector('#wait').onclick=()=>copy(new Promise(resolve=>window.finishCopy=resolve));
            document.querySelector('#now').onclick=()=>copy('B');
            """,valueKey:"value",checks:[.init(selector:"#wait")])
        let views = try sessions.enumerated().map { index, session -> WKWebView in
            session.isolated = true
            session.testClipboard = board
            let web = session.makeView()
            web.frame = NSRect(x:index*300,y:0,width:300,height:220)
            panel.contentView?.addSubview(web)
            session.load(try app.markup(),state:["value":"ready"])
            return web
        }
        panel.orderBack(nil)
        try await GoalProtocolCheck.waitFor { sessions.allSatisfy { $0.ready } }
        for race in [false,true] {
            try await CardAppProbe.click(views[0],"#wait")
            try await GoalProtocolCheck.waitFor { try await views[0].evaluateJavaScript("window.outcome==='pending'") as? Bool == true }
            if race {
                try await CardAppProbe.click(views[1],"#now")
                try await GoalProtocolCheck.waitFor { board.string(forType:.string) == "B" }
            }
            let version = board.changeCount
            _ = try await views[0].evaluateJavaScript("window.finishCopy('A');true")
            try await GoalProtocolCheck.waitFor { try await views[0].evaluateJavaScript("window.outcome!=='pending'") as? Bool == true }
            let result = try await views[0].evaluateJavaScript("window.outcome") as? String
            if race {
                if result != "cancelled" || board.changeCount != version || board.string(forType:.string) != "B" {
                    failures.append("Delayed card overwrote the newer copy")
                }
            } else if result != "copied" || board.string(forType:.string) != "A" {
                throw AppError.message("Uncontested delayed copy failed")
            }
        }
    }

    static func moveRunningCard() async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        let id = UUID()
        defer {
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        let app = CardProgram(html: """
            <button style="padding:12px 18px">Rotate</button> <output>0°</output>
            """, script: """
            let angle = 0;
            document.querySelector('button').onclick = () => {
                angle += 45;
                document.querySelector('output').textContent = angle + '°';
            };
            """, valueKey: "reading", checks: [.init(selector:"button", text:"45°")])
        let card = TaskSurface(title:"Prism", markup:try app.markup(), fields:[], actions:[], state:["reading":"Prism"])
        try model.commitTaskSurface(card, id:id, ticket:nil)
        guard model.selectTask(id, expanded:true) else { throw PipelineFailure.presentation }
        func rendered(_ window: NSWindow, _ expected: String, line: Int = #line) async throws -> WKWebView {
            var observation = "no visible card"
            for _ in 0..<80 {
                if let web = model.projectMounts.allObjects.first(where: { $0.id == id && $0.view?.window === window && $0.ready() })?.view as? WKWebView,
                   window.isVisible, !web.isHiddenOrHasHiddenAncestor, !web.visibleRect.isEmpty {
                    observation = try await web.evaluateJavaScript("document.body.innerText") as? String ?? ""
                    if observation.contains("Rotate") && observation.contains(expected) { return web }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw AppError.message("Card move at line \(line) expected \(expected), saw \(observation)")
        }
        let page = try await rendered(launcher.panel, "0°")
        try await CardAppProbe.click(page, "button")
        _ = try await rendered(launcher.panel, "45°")
        model.detachTask(id, at:NSPoint(x:-16000, y:-16000))
        guard let window = model.floatingWindows.panel(for:id) else { throw PipelineFailure.presentation }
        window.setContentSize(NSSize(width: 300, height: 180))
        let moved = try await rendered(window, "45°")
        try await CardAppProbe.click(moved, "button")
        _ = try await rendered(window, "90°")
        try await GenerativeLatencyCheck.capture(window, to:URL(fileURLWithPath:"/tmp/orvlet-moved-program.png"))
        model.returnToCapsule(id)
        guard model.selectTask(id, expanded:true) else { throw PipelineFailure.presentation }
        _ = try await rendered(launcher.panel, "90°")
    }

    private static func pickerOutput(_ panel: NSPanel) async throws {
        let data = try sampleFrame().1.base64EncodedString(options:.lineLength64Characters)
        var program = CardProgram(html:"""
            <main><div class="row"><label>选择图片<input id="pick" type=file accept="image/*"></label>
            <button>粘贴图片</button></div><canvas width="204" height="64"></canvas></main>
            """, script:"""
              document.querySelector('input').onchange=async e=>{
                const image=new Image();
                image.src=URL.createObjectURL(e.target.files[0]);
                await image.decode();
                document.querySelector('canvas').getContext('2d').drawImage(image,0,0,204,64);
                URL.revokeObjectURL(image.src);
              };
            """, css:".row,label{display:flex;align-items:center;gap:8px}.row button{white-space:nowrap}canvas{display:block;margin-top:10px}",
            checks:[.init(selector:"button",visibleText:"粘贴图片"),
                    .init(selector:"#pick",value:"data:image/png;base64,"+data,visual:true,goal:"load",sampleFile:"palette.png",resultSelector:"canvas")])
        func verify(_ app: CardProgram) async throws {
            _ = try await CardAppProbe.verify(TaskSurface(title:"Palette",markup:app.markup(),fields:[],actions:[],state:[:]),interactions:["load"])
        }
        try await verify(program)
        let originalSize = panel.contentLayoutRect.size
        let session = CardAppSession()
        session.isolated = true
        session.interfaceLanguage = .english
        let web = session.makeView()
        panel.setContentSize(NSSize(width:300,height:134))
        panel.contentView = web
        defer { session.invalidate(); panel.contentView = nil; panel.setContentSize(originalSize) }
        session.load(try program.markup(),state:[:])
        try await GoalProtocolCheck.waitFor { session.ready }
        guard try await web.evaluateJavaScript("""
            (()=>{const b=document.querySelector('#pick').getBoundingClientRect(),
              label=document.querySelector('label').getBoundingClientRect(),paste=document.querySelector('button').getBoundingClientRect();
              return b.width>=110 && label.height<=46 && b.right<=paste.left && paste.right<=innerWidth;})()
            """) as? Bool == true else { throw AppError.message("An inline file picker squeezed its caption or neighbour") }
        let image = try await web.takeSnapshot(configuration:nil)
        if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data:tiff)?.representation(using:.png,properties:[:]) {
            try png.write(to:URL(fileURLWithPath:"/tmp/orvlet-narrow-after.png"))
        }
        program.script = ""
        for region in ["canvas","#pick","main",nil] {
            program.checks[1].resultSelector = region
            do {
                try await verify(program)
                throw AppError.message("A label or the filename alone proved the import")
            } catch let error as ToolArgumentError where error.checkStep == 2 &&
                (error.checkFailure == .result || error.checkFailure == .coverage) {}
        }
        program.checks[1].value = "data:image/png;base64,a@b!"
        do {
            try await verify(program)
            throw AppError.message("Invalid sample bytes reached the file chooser")
        } catch let error as ToolArgumentError where error.checkStep == 2 && error.reasonCode == "sample_encoding" {}
    }

    static func surfaceDefaults(_ panel: NSPanel) async throws {
        try await pickerOutput(panel)
        guard let tool = AgentToolRegistry.definitions.first(where:{ ($0["function"] as? [String:Any])?["name"] as? String == "present_ui" }),
              let function = AgentToolRegistry.brief(tool)["function"] as? [String:Any],
              let parameters = function["parameters"] as? [String:Any],
              let fields = parameters["properties"] as? [String:Any] else { throw PipelineFailure.execution }
        var missing = [String]()
        guard fields["fileView"] != nil, fields["app"] != nil else { throw AppError.message("Missing native or custom surface in the first decision") }
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let owner = UUID()
        let other = UUID()
        let picker = AttachmentPicker(model:model,owner:owner,multiple:true)
        guard picker.menu() == nil else { throw PipelineFailure.execution }
        let app = CardProgram(html:"""
            <section class="calm-surface">
              <label for="pick">添加本地图片</label>
              <input type="file" id="pick" multiple>
              <output id="result" class="calm-label">还没有收藏图片</output>
            </section>
            """,script:"""
              const picker=document.querySelector('#pick');
              picker.onchange=()=>document.querySelector('#result').textContent=picker.files[0].name;
            """,checks:[.init(selector:"#pick", value:"data:image/png;base64," + (try sampleFrame().1.base64EncodedString()), text:"Swatches.png",sampleFile:"Swatches.png")])
        func height(_ app:CardProgram) async throws -> Double {
            try await model.agent.checkSurface(TaskSurface(title:"Sample",markup:app.markup(),fields:[],actions:[],state:[:]))
        }
        let measured = try await height(app)
        if !(100...170).contains(measured) { missing.append("A short page opened at \(measured) pt") }
        var designed = app
        designed.height = 340
        designed.css = "#pick { border-radius:0; background:#126342 }"
        if try await height(designed) != 340 { missing.append("An explicit page height changed") }
        let plain = CardProgram(html:"<input type=file><output></output>",script:"""
          document.querySelector('input').onchange=async event=>{
            const file=event.target.files[0];
            document.querySelector('output').textContent=(await file.text()).toUpperCase();
          }
          """,checks:[.init(selector:"input", value:"carton 79", text:"CARTON 79",sampleFile:"label.txt")])
        try await CardAppProbe.verify(TaskSurface(title:"Labels",markup:plain.markup(),fields:[],actions:[],state:[:]))
        var custom = plain
        custom.html = "<button id=importer>Read</button><input type=file hidden><output></output>"
        custom.script += "\ndocument.querySelector('button').onclick=()=>document.querySelector('input').click();"
        custom.checks = [.init(selector:"#importer",value:"carton 79",text:"CARTON 79",sampleFile:"label.txt")]
        _ = try await height(custom)
        var broken = plain
        broken.script = ""
        do {
            try await CardAppProbe.verify(TaskSurface(title:"Labels",markup:broken.markup(),fields:[],actions:[],state:[:]))
            throw AppError.message("A filename appeared without the required import result")
        } catch let error as ToolArgumentError where error.checkFailure == .result {}
        try model.storeAttachments([.clipboardText("Hidden")],to:owner,captured:true)
        try model.storeAttachments([.clipboardText("Private")],to:owner,localOnly:true)
        try model.storeAttachments([.clipboardText("Other")],to:other)
        guard picker.menu() == nil else { throw AppError.message("A private or unrelated item appeared in the picker") }
        let originalSize = panel.contentView?.frame.size ?? panel.contentLayoutRect.size
        defer { panel.setContentSize(originalSize) }
        for dark in [false,true] {
            let session = CardAppSession()
            session.isolated = true
            session.interfaceLanguage = .chinese
            let web = session.makeView()
            web.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
            panel.setContentSize(NSSize(width:dark ? 300 : 440,height:measured))
            panel.contentView = web
            defer { panel.contentView = nil; session.invalidate() }
            session.load(try app.markup(),state:[:])
            try await GoalProtocolCheck.waitFor { session.ready }
            try await Task.sleep(for:.milliseconds(100))
            let fits = try await web.evaluateJavaScript("""
              (()=>{const input=document.querySelector('#pick'),b=input.getBoundingClientRect();
                return b.width<=innerWidth && b.height>=30 && document.body.scrollWidth<=innerWidth &&
                  document.elementFromPoint(b.x+b.width/2,b.y+b.height/2)===input})()
              """)
            if fits as? Bool != true { missing.append("file input has no usable hit area in \(dark ? "dark" : "light")") }
            func render(_ stage:String) async throws {
                let page = try await web.takeSnapshot(configuration:nil)
                let fill = NSColor(CalmVisualStyle.windowFill(dark ? .dark : .light))
                let image = NSImage(size:page.size,flipped:false) { bounds in
                    fill.setFill()
                    bounds.fill()
                    page.draw(in:bounds)
                    return true
                }
                guard let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data:data),
                      let png = bitmap.representation(using:.png,properties:[:]) else { throw PipelineFailure.presentation }
                try png.write(to:URL(fileURLWithPath:"/tmp/orvlet-picker-\(dark ? "dark" : "light")-\(stage).png"))
            }
            try await render("empty")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:url) }
            let source = url.appendingPathComponent("Swatches.png")
            try sampleFrame().1.write(to:source)
            try model.importAttachments([source],to:owner)
            guard let menu = picker.menu(), let item = model.attachments(for:owner).last else { throw PipelineFailure.presentation }
            menu.performActionForItem(at:menu.numberOfItems - 1)
            guard case .attached(let selected) = picker.choice, selected == [item],
                  (try? picker.files(model.attachments(for:other))) == nil else { throw PipelineFailure.execution }
            let files = try picker.files(selected)
            defer { for file in files { try? FileManager.default.removeItem(at:file.deletingLastPathComponent()) } }
            guard let file = files.first, try Data(contentsOf:file) == Data(contentsOf:source) else { throw PipelineFailure.presentation }
            session.testSelection = files
            try await CardAppProbe.click(web,"#pick")
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('#result').innerText") as? String == source.lastPathComponent }
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('#pick').dataset.ferrilaPicked") as? String == "1" }
            let readable = try await web.evaluateJavaScript("""
              (()=>{const input=document.querySelector('#pick'),style=getComputedStyle(input);
                return (style.fontSize==='0px'||style.color==='rgba(0, 0, 0, 0)') &&
                  input.getBoundingClientRect().width<=innerWidth && input.files.length===1})()
              """)
            if readable as? Bool != true { missing.append("Native selected name overlaps the custom picker") }
            try await render("filled")
            model.removeAttachment(item,from:owner)
            guard (try? picker.files(selected)) == nil else { throw AppError.message("The picker used a removed attachment") }
        }
        if !missing.isEmpty { throw AppError.message(missing.joined(separator:", ")) }
    }

    static func fileControls(_ panel: NSPanel) async throws {
        try await surfaceDefaults(panel)
        let app = CardProgram(html:"""
            <canvas width="4" height="3"></canvas>
            <button id="save">裁剪并导出 PNG</button><button id="table" data-download>CSV</button>
            <button id="delayed" hidden>Async</button><button id="reset">Reset</button><button id="pick">更换图片</button><input type="file" hidden>
            """,script:"""
            const canvas = document.querySelector('canvas');
            const ctx = canvas.getContext('2d');
            ctx.fillStyle = '#00ff00'; ctx.fillRect(1,1,2,1);
            function download(name,url) {
              const a = document.createElement('a');
              a.download = name; a.href = url; a.click();
            }
            document.querySelector('#save').onclick = () => {
              const out = document.createElement('canvas');
              out.width = 2; out.height = 1;
              out.getContext('2d').drawImage(canvas,1,1,2,1,0,0,2,1);
              download('selection.png',out.toDataURL());
            };
            document.querySelector('#table').onclick = () => {
              const url = URL.createObjectURL(new Blob(['x,y\\n3,7'],{type:'text/csv'}));
              download('points.csv',url); URL.revokeObjectURL(url);
            };
            document.querySelector('#reset').onclick = e => {
              e.target.textContent = 'Ready';
              setTimeout(()=>download('wrong.txt','data:text/plain,wrong'),10);
            };
            document.querySelector('#delayed').onclick = () => exportFile('stale.txt',
              new Promise((_,reject)=>{ window.rejectOld = reject; }));
            document.querySelector('#pick').onclick = () => document.querySelector('input').click();
            """,valueKey:"size",checks:[.init(selector:"#save",download:"selection.png"),.init(selector:"#table",download:"points.csv")])
        let session = CardAppSession()
        session.isolated = true
        let web = session.makeView()
        panel.contentView = web
        defer { session.invalidate(); panel.contentView = nil }
        session.load(try app.markup(),state:["size":"4x3"])
        try await GoalProtocolCheck.waitFor { session.ready || session.issue != nil }
        _ = try await web.evaluateJavaScript("document.querySelector('#save').click()")
        try await Task.sleep(for:.milliseconds(100))
        guard session.exported == nil else { throw AppError.message("Script opened a download without a gesture") }
        try await CardAppProbe.click(web,"#reset")
        try await Task.sleep(for:.milliseconds(150))
        guard session.exported == nil else { throw AppError.message("A timer borrowed an unrelated gesture") }
        _ = try await web.evaluateJavaScript("const d=document.querySelector('#delayed'); d.hidden=false; d.dataset.download=''")
        try await CardAppProbe.click(web,"#delayed")
        try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("typeof window.rejectOld==='function'") as? Bool == true }
        try await CardAppProbe.click(web,"#save")
        try await GoalProtocolCheck.waitFor { session.exported != nil || session.issue != nil }
        guard let png = session.exported, png.filename == "selection.png",
              let pixels = NSBitmapImageRep(data:png.data), pixels.pixelsWide == 2, pixels.pixelsHigh == 1,
              let sample = pixels.colorAt(x:0,y:0)?.usingColorSpace(.sRGB), sample.greenComponent > 0.9,
              sample.redComponent < 0.1, sample.blueComponent < 0.1 else {
            throw AppError.message(session.issue ?? "Cropped pixels did not reach Save As")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at:url) }
        _ = try await web.evaluateJavaScript("window.rejectOld()")
        try await Task.sleep(for:.milliseconds(120))
        guard session.exported == png, session.issue == nil else { throw AppError.message("A stale failure erased another file") }
        session.finishExport(to:nil)
        session.finishExport(to:url)
        guard session.exportResult == .cancelled, !FileManager.default.fileExists(atPath:url.path) else {
            throw AppError.message("A cancelled export wrote a file")
        }
        try await CardAppProbe.click(web,"#save")
        try await GoalProtocolCheck.waitFor { session.exported != nil }
        session.finishExport(to:url)
        guard session.exportResult == .saved, try Data(contentsOf:url) == png.data else {
            throw AppError.message("A save receipt did not match the written bytes")
        }
        session.testSelection = [url]
        try await CardAppProbe.click(web,"#pick")
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("document.querySelector('input').files[0]?.size || 0") as? Int == png.data.count
        }
        try await CardAppProbe.click(web,"#table")
        try await GoalProtocolCheck.waitFor { session.exported?.filename == "points.csv" || session.issue != nil }
        guard session.exported == WorkflowOutput(filename:"points.csv",data:Data("x,y\n3,7".utf8)) else {
            throw AppError.message(session.issue ?? "Blob download lost its content")
        }
        session.finishExport(to:url.appendingPathComponent("invalid"))
        guard session.exportResult == .failed else { throw AppError.message("A failed write was reported as saved") }
        var candidate = app
        func verify() async throws {
            try await CardAppProbe.verify(TaskSurface(title:"Studio",markup:try candidate.markup(),fields:[],actions:[],state:["size":"4x3"]))
        }
        try await verify()
        candidate.checks = [.init(selector:"#reset",text:"Ready")]
        do { try await verify(); throw AppError.message("An unrelated control verified a download") }
        catch let error as ToolArgumentError where error.path == "$.app.checks" {}
        candidate.checks = [.init(selector:"#table")]
        candidate.script += """
            document.querySelector('#table').onclick = () => exportFile('report.txt',
              new Promise(resolve=>setTimeout(()=>resolve(new Blob(['ok'])),50)));
            """
        try await verify()
        candidate.script += "document.querySelector('#table').onclick = e => e.target.textContent='Done';"
        candidate.checks = [.init(selector:"#table",text:"Done")]
        do { try await verify(); throw AppError.message("Text substituted for file bytes") }
        catch let error as ToolArgumentError where error.path == "$.app.checks" {}
        candidate.html = "<main></main>"
        candidate.script = """
            const root = document.querySelector('main');
            const render = () => root.innerHTML = '<button data-download>Report</button>';
            root.onclick = () => { exportFile('report.txt',new Blob(['ok'])); render(); };
            render();
            """
        candidate.checks = [.init(selector:"main button",download:"report.txt")]
        try await verify()
        candidate.html += "<button data-download>Report</button>"
        do { try await verify(); throw AppError.message("One report control covered two instances") }
        catch let error as ToolArgumentError where error.path == "$.app.checks" {}
        var failures = [String]()
        func requireUntested(_ message: String) async throws {
            do { try await verify(); failures.append(message) }
            catch let error as ToolArgumentError where error.path == "$.app.checks" && error.issue.contains("every download control") {}
        }
        candidate.html = "<main><button data-download='part'>Save</button><button data-download='part'>Save</button></main>"
        candidate.script = """
            const root = document.querySelector('main');
            root.onclick = e => {
              exportFile('part.txt',new Blob(['part']));
              root.append(e.target);
            };
            """
        candidate.checks = [.init(selector:"main button:first-child",download:"part.txt"),
                            .init(selector:"main button:last-child",download:"part.txt")]
        try await requireUntested("Moving a tested control covered its untested twin")
        candidate.checks[1] = .init(selector:"main button:first-child",download:"part.txt")
        try await verify()

        candidate.html = "<button id='out' data-download='score'>Export</button><button id='switch'>Next</button>"
        candidate.script = """
            const out = document.querySelector('#out');
            out.onclick = () => exportFile('part.txt',new Blob([out.dataset.download]));
            document.querySelector('#switch').onclick = e => {
              out.dataset.download = 'lyrics'; e.target.textContent = 'Lyrics';
            };
            """
        candidate.checks = [.init(selector:"#out",download:"part.txt"),.init(selector:"#switch",text:"Lyrics")]
        try await requireUntested("Same selector reused a score receipt for lyrics")
        candidate.checks.append(.init(selector:"#out",download:"part.txt"))
        try await verify()

        candidate.html = "<a download='tides.txt' href='data:text/plain,high'>Save</a><button>Change</button>"
        candidate.script = """
            document.querySelector('button').onclick = e => {
              const a = document.querySelector('a');
              a.download = 'depth.txt'; a.href = 'data:text/plain,20'; e.target.textContent = 'Depth';
            };
            """
        candidate.checks = [.init(selector:"a",download:"tides.txt"),.init(selector:"button",text:"Depth")]
        try await requireUntested("Anonymous link reused tide coverage for depth")
        candidate.checks.append(.init(selector:"a",download:"depth.txt"))
        try await verify()

        candidate.html = "<button data-download='map'>Map</button>"
        candidate.script = """
            document.querySelector('button').onclick = e => {
              exportFile('map.txt',new Blob(['shore']));
              e.target.insertAdjacentHTML('beforebegin','<p>Ready</p>');
            };
            """
        candidate.checks = [.init(selector:"button",download:"map.txt")]
        do { try await verify() } catch { failures.append("Moving an unchanged action lost coverage: " + error.localizedDescription) }
        if !failures.isEmpty { throw AppError.message(failures.joined(separator:" / ")) }
        candidate = app
        candidate.checks = [.init(selector:"#save",download:"missing.png"),.init(selector:"#table")]
        do { try await verify(); throw AppError.message("Unexpected download passed") }
        catch let error as ToolArgumentError where error.path == "$.app.checks" {}
    }

    static func stateBinding(_ panel:NSPanel) async throws {
        try await WebRenderer.shared.wait()
        let session = CardAppSession(), size = panel.contentLayoutRect.size
        session.privateClipboard = true
        let web = session.makeView()
        panel.setContentSize(NSSize(width:284,height:190))
        panel.contentView = web
        defer { session.invalidate(); panel.contentView = nil; panel.setContentSize(size) }
        var writes = [String](), rejections = 0
        session.persist = { patch in
            guard let value = patch["trail"] else {return false}
            writes.append(value)
            return !value.hasSuffix("X")
        }
        session.onFileError = { _,_ in rejections += 1 }
        let app = CardProgram(html:"""
            <main class="calm-stack"><output></output><div class="calm-columns">
            <button id="B">Birch</button><button id="C">Cedar</button></div></main>
            """, script:"""
            const output=document.querySelector('output');
            const change=bindState(s=>output.textContent=s.trail);
            window.jobs=[];
            window.replaceTrail=trail=>jobs.push(change({trail}).then(String,e=>e.name));
            for(const b of document.querySelectorAll('button')) b.onclick=()=>replaceTrail(state.trail+b.id);
            """, valueKey:"trail", checks:[.init(selector:"#B",expect:["trail":"AB"],text:"AB",resultSelector:"output")])
        session.load(try app.markup(),state:["trail":"A"])
        try await GoalProtocolCheck.waitFor { session.ready || session.issue != nil }
        guard session.ready else { throw PipelineFailure.presentation }
        let seen = try await web.callAsyncJavaScript("""
            const text=()=>document.querySelector('output').textContent;
            const [b,c]=document.querySelectorAll('button');
            const result=[text()];
            b.click();c.click();
            result.push(text(),...(await Promise.all(jobs)));
            replaceTrail("X");
            result.push(await jobs[2],text());
            replaceTrail("X");replaceTrail("BC");
            result.push(await jobs[3],await jobs[4],text());
            const left=b.getBoundingClientRect(),right=c.getBoundingClientRect();
            if (left.width>0 && Math.abs(left.width-right.width)<1 && left.right<right.left &&
                Math.abs(left.top-right.top)<1 && right.right<=innerWidth) result.push("fits");
            return result;
            """, arguments:[:],in:nil,contentWorld:.page) as? [String]
        guard seen == ["A","ABC","saved","saved","InvalidStateError","ABC","InvalidStateError","saved","BC","fits"],
              session.state["trail"] == "BC", rejections == 2, writes == ["AB","ABC","X","X","BC"] else {
            throw AppError.message("Local projections lost an edit, a save rejection or their compact layout.")
        }
        let toggles = try await web.callAsyncJavaScript("""
            const [a,b]=document.querySelectorAll('button');
            const rect=()=>JSON.stringify(a.getBoundingClientRect());
            const fill=el=>getComputedStyle(el).backgroundColor;
            const before=rect();
            for(const attr of ['aria-pressed','aria-checked','aria-selected']){
                a.setAttribute(attr,'true'); b.setAttribute(attr,'false');
                if(fill(a)===fill(b)||fill(a)===getComputedStyle(a).color||rect()!==before)return false;
                a.removeAttribute(attr); b.removeAttribute(attr);
            }
            a.setAttribute('aria-pressed','true');
            a.style.backgroundColor='rgb(4, 32, 85)';
            return fill(a)==='rgb(4, 32, 85)' && rect()===before;
            """, arguments:[:],in:nil,contentWorld:.page) as? Bool
        guard toggles == true else { throw AppError.message("Toggle states lost their feedback, layout or custom fill.") }
    }

    private static func downloadBinding(_ panel:NSPanel) async throws {
        let session = CardAppSession()
        session.privateClipboard = true
        let web = session.makeView()
        panel.contentView = web
        defer { session.invalidate(); panel.contentView = nil }
        let app = CardProgram(html:"""
            <input value="data:text/plain,café">
            <button id="save" data-download="note">Save</button>
            <button id="binary" data-download="bytes">Bytes</button>
            <button id="reject" data-download="unavailable">Unavailable</button>
            """,script:"""
            const q = key => document.querySelector(key);
            window.reads = 0;
            bindDownload(q('#save'),'note.txt',()=>{window.reads++;return q('input').value});
            bindDownload(q('#binary'),'raw.bin',async()=>new Blob([new Uint8Array([0,255,65])]));
            bindDownload(q('#reject'),'empty.txt',()=>{throw Error('no content')});
            """,checks:[.init(selector:"#save",download:"note.txt")])
        session.load(try app.markup(),state:[:])
        try await GoalProtocolCheck.waitFor { session.ready || session.issue != nil }
        let reads = try await web.evaluateJavaScript("document.querySelector('#save').click(); window.reads") as? Int
        guard reads == 0, session.exportResult == nil else { throw AppError.message("A script triggered a download.") }
        func press(_ button:String, filename:String, bytes:Data, cancel:Bool = false) async throws {
            try await CardAppProbe.click(web,button)
            try await GoalProtocolCheck.waitFor { session.exported != nil || session.issue != nil }
            guard let output = session.exported, output.filename == filename, output.data == bytes else {
                throw AppError.message("The download did not contain the result at the time of the click.")
            }
            if cancel {
                session.finishExport(to:nil)
                guard session.exportResult == .cancelled, session.issue == nil else { throw PipelineFailure.execution }
                return
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + filename)
            defer { try? FileManager.default.removeItem(at:url) }
            session.finishExport(to:url)
            guard session.exportResult == .saved, try Data(contentsOf:url) == bytes else { throw PipelineFailure.execution }
        }
        try await press("#save",filename:"note.txt",bytes:Data("data:text/plain,café".utf8),cancel:true)
        let literal = "  002 + %41 / #23 & Cafe\u{301} 记录  "
        _ = try await web.callAsyncJavaScript("document.querySelector('input').value = literal",
                                             arguments:["literal":literal],in:nil,contentWorld:.page)
        try await press("#save",filename:"note.txt",bytes:Data(literal.utf8))
        try await press("#binary",filename:"raw.bin",bytes:Data([0,255,65]))
        try await CardAppProbe.click(web,"#reject")
        try await GoalProtocolCheck.waitFor { session.exportResult == .failed }
        guard session.exported == nil, session.issue != nil else { throw AppError.message("An invalid export reused old bytes.") }
    }

    private static func runtimeReceipts(_ panel:NSPanel) async throws {
        var failures = [String]()
        let session = CardAppSession()
        session.privateClipboard = true
        session.isolated = true
        let web = session.makeView(explicitActions:["sendMail"])
        panel.contentView = web
        defer { session.invalidate(); panel.contentView = nil }
        var actions = [String]()
        session.action = { name, _ in actions.append(name) }
        let app = CardProgram(html:"""
            <input type="email" data-field="input" required>
            <button id="submit" type="button" data-action="sendMail">Send</button>
            <button id="reset" type="button" data-action="process">Reset</button>
            <button id="plain" data-action="ordinary">Submit</button>
            <button id="export" data-download="report">Export</button>
            <button id="reject" data-download="bad">Bad export</button>
            <button id="save">Save</button>
            """, script:"""
            const field=document.querySelector('input'), submit=document.querySelector('#submit');
            field.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();submit.click()}};
            window.field=field;window.sendControl=submit;
            window.receipts={};
            const track=async(name,promise)=>{
              receipts[name]='pending';
              try { receipts[name]=String(await promise) }
              catch(e) { receipts[name]=e.name }
            };
            document.querySelector('#export').onclick=()=>track('file',exportFile('item.txt',new Blob(['café'])));
            document.querySelector('#reject').onclick=()=>track('error',exportFile('bad.txt',Promise.reject(Error('no bytes'))));
            document.querySelector('#save').onclick=()=>track('state',save({note:'proposal'}));
            window.note=()=>state.note;
            window.persistNote=(id,note)=>track(id,save({note}));
            """,valueKey:"note",checks:[.init(selector:"#save",expect:["note":"proposal"])])
        session.load(try app.markup(),state:["input":"invalid","note":"original"])
        try await GoalProtocolCheck.waitFor { session.ready || session.issue != nil }
        func click(_ target: String) async throws {
            try await CardAppProbe.click(web,target)
            _ = try await web.evaluateJavaScript("void 0")
            try await Task.sleep(for:.milliseconds(65))
        }
        func receipt(_ name:String) async throws -> String {
            try await web.evaluateJavaScript("receipts.\(name) || 'absent'") as? String ?? "missing"
        }
        try await click("#submit")
        try await click("#plain")
        if !actions.isEmpty { failures.append("invalid email submitted") }
        actions.removeAll()
        try await click("#reset")
        if actions != ["process"] { failures.append("non-submit action blocked") }
        actions.removeAll()
        _ = try await web.evaluateJavaScript("field.value='a@example.org';field.focus()")
        try CardAppProbe.press(web,flags:.control)
        try await Task.sleep(for:.milliseconds(95))
        if !actions.isEmpty { failures.append("undeclared shortcut submitted") }
        actions.removeAll()
        _ = try await web.evaluateJavaScript("sendControl.setAttribute('aria-keyshortcuts','Control+Enter');field.focus()")
        try CardAppProbe.press(web,flags:.control)
        try await Task.sleep(for:.milliseconds(95))
        if actions != ["sendMail"] { failures.append("declared shortcut not delivered") }
        session.isolated = false
        try await click("#export")
        try await GoalProtocolCheck.waitFor { session.exported != nil }
        if try await receipt("file") != "pending" { failures.append("export resolved before save") }
        session.finishExport(to:nil)
        try await Task.sleep(for:.milliseconds(70))
        if try await receipt("file") != "AbortError" { failures.append("cancelled export reported success") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".txt")
        defer { try? FileManager.default.removeItem(at:url) }
        try await click("#export")
        try await GoalProtocolCheck.waitFor { session.exported != nil }
        session.finishExport(to:url)
        try await Task.sleep(for:.milliseconds(70))
        if try await receipt("file") != "saved" || (try? String(contentsOf:url,encoding:.utf8)) != "café" {
            failures.append("verified export receipt missing")
        }
        try await click("#export")
        try await GoalProtocolCheck.waitFor { session.exported != nil }
        session.finishExport(to:url.appendingPathComponent("invalid"))
        try await Task.sleep(for:.milliseconds(70))
        if try await receipt("file") != "NotWritableError" { failures.append("write failure reported success") }
        try await click("#reject")
        if try await receipt("error") != "NotReadableError" { failures.append("rejected bytes reported success") }
        session.persist = { _ in false }
        try await click("#save")
        let state = try await web.evaluateJavaScript("window.note()") as? String
        if state != "original" || session.state["note"] != "original" { failures.append("failed save left divergent state") }
        if try await receipt("state") != "InvalidStateError" { failures.append("missing rejection for failed save") }
        session.persist = { $0["note"] == "latest" }
        let rapid = try await web.callAsyncJavaScript("""
            const first=persistNote('first','rejected'), second=persistNote('second','latest');
            const immediate=note();
            await Promise.all([first,second]);
            await persistNote('third','rejected');
            return [immediate,note(),receipts.first,receipts.second,receipts.third];
            """, arguments:[:],in:nil,contentWorld:.page) as? [String]
        if rapid != ["latest","latest","InvalidStateError","saved","InvalidStateError"] || session.state["note"] != "latest" {
            failures.append("overlapping saves lost the latest confirmed edit")
        }
        var partial = CardProgram(html:"<button id='advance'>Next</button><button id='stop'>Stop</button><output>Ready</output>",
            script:"document.querySelector('#advance').onclick=()=>save({n:'1'})",
            valueKey:"n",checks:[.init(selector:"#advance",expect:["n":"1"]),.init(selector:"#stop",text:"Ready")])
        func queue() throws -> TaskSurface {
            TaskSurface(title:"Queue",markup:try partial.markup(),fields:[],actions:[],state:["n":"0"])
        }
        do {
            try await CardAppProbe.verify(queue())
            failures.append("one success hid a second unchanged result")
        } catch let error as ToolArgumentError where error.checkFailure == .coverage && error.checkStep == 2 {}
        let goals = try DeliveryGoal.decode([["evidence":"project","target":"new","result":"Queue controls",
                                              "interactions":["advance","stop"]] as [String:Any]])
        try DeliveryGoal.validate(goals)
        let required = Set(goals[0].interactions ?? [])
        partial.checks = [.init(selector:"#advance",expect:["n":"1"],goal:"advance")]
        for checks in [partial.checks,partial.checks + [.init(selector:"output",visibleText:"Ready",goal:"stop")]] {
            partial.checks = checks
            do {
                try await CardAppProbe.verify(queue(),interactions:required)
                failures.append("a missing interaction passed verification")
            } catch let error as ToolArgumentError where error.checkFailure == .coverage && error.issue.contains("stop") {}
        }
        partial.html += "<button id='alsoStop'>Pause</button>"
        partial.script += "; document.querySelector('#alsoStop').onclick=document.querySelector('#stop').onclick=()=>save({n:'2'})"
        partial.checks[1] = .init(selector:"#stop",expect:["n":"2"],goal:"stop")
        try await CardAppProbe.verify(queue(),interactions:required)
        if !failures.isEmpty { throw AppError.message(failures.joined(separator:" / ")) }
    }

    static func run() async throws -> [String] {
        var results = [String]()
        results += try await GeneratedToolCheck.run()
        func require(_ condition: Bool, _ label: String) throws {
            guard condition else { throw AppError.message(label) }
            results.append(label)
        }
        func wait(_ message: String, _ predicate: () async throws -> Bool) async throws {
            do { try await GoalProtocolCheck.waitFor(predicate) }
            catch { throw AppError.message(message + " — " + error.localizedDescription) }
        }
        let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:300,height:220),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed = false
        defer { panel.contentView = nil; panel.close() }
        try await cardModelProgress(panel)
        results.append("A floating card keeps AI progress, output and cancellation local while an unrelated request remains in the strip")
        results.append("Card feedback persists the stronger model only for the selected project and the footer restores a manual or default choice")
        try await readingModelChoice(panel)
        results.append("Reading cards use the same controls and retain the choice through follow-ups without replaying earlier inputs")
        try await cardModelSettings()
        results.append("Card generation defaults to Luna Standard and keeps per-card settings separate from response modes and custom endpoints")
        try await stateBinding(panel)
        results.append("Two immediate gestures persist in order, a failed save redraws the prior value and a later edit survives")
        try await downloadBinding(panel)
        results.append("A bound download reads the latest text or binary once per real click, supports cancellation and rejects missing output")
        try await runtimeReceipts(panel)
        results.append("Save and export receipts reflect actual outcomes, shortcuts and validity are honored, each asserted effect needs its own proof")
        try await pasteText()
        results.append("Text paste preserves drafts on cancellation, stale data and synthetic clicks. Both clipboard read APIs and copying work in a rendered card")
        try await legacyControls()
        results.append("An older unsampled paste fills one field once. A misleading caption grants no read. A picker only returns the current selection")
        try await pasteImages()
        results.append("A real card button and Cmd+V draw PNG and TIFF pixels once each without duplicating attachments or consuming text")
        results += try await deviceAccess()
        try await fileControls(panel)
        results.append("Custom and native views are available together. Text and image files exercise real input handlers, stale and private choices stay out")
        results.append("A real click exports cropped PNG pixels and CSV bytes, a chooser supplies a replacement file, synthetic and mismatched downloads fail")
        results.append("Rebound score and tide exports need new bytes. Redrawing or moving the same action keeps coverage and duplicate controls remain distinct")
        try await formKeys(panel)
        try await gestures(panel)
        let dial = CardProgram(html:"""
            <button aria-label="Prism" aria-keyshortcuts="F7" style="width:76px;height:76px">
              <svg viewBox="0 0 48 48"><path d="M8 8H40L8 40Z" fill="#5650a0"/></svg>
            </button><output>0°</output>
            """,script:"""
            document.querySelector('button').onkeydown = e => {
                if (e.key !== 'F7' || !e.isTrusted) return;
                e.preventDefault();
                const angle = (Number(state.angle) + 90) % 360;
                save({angle:String(angle)});
                document.querySelector('path').setAttribute('transform','rotate('+angle+' 24 24)');
                document.querySelector('output').textContent=angle+'°';
            };
            """,valueKey:"angle",checks:[
                .init(selector:"button",expect:["angle":"90"],text:"90°",key:"F7",visual:true),
                .init(selector:"button",expect:["angle":"180"],text:"180°",key:"F7",visual:true)])
        try await CardAppProbe.verify(TaskSurface(title:"Prism",markup:try dial.markup(),fields:[],actions:[],state:["angle":"0"]))
        results.append("A native F7 shortcut rotates a prism twice with matching saved angles, output and pixels")
        results.append("A real WebKit Return activates the bound action once with the current draft")
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName:suite)!
        let model = AppModel(defaults:defaults)
        model.isLiveTest = true
        model.persistHistory = false
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName:suite)
        }
        try await authoredPresentation(panel, model:model, defaults:defaults)
        results.append("Author-defined actions, labels and independent layouts survive updates and reload")
        let id = UUID()
        var initial = TaskSurface(title:"Seats",markup:try TaskForm(inputs:[],outputs:[.init(key:"seat",label:"Seat")],
            buttons:[],compactSubject:"Seats",compactKey:"seat").markup(),fields:[],actions:[],state:["seat":"A","memo":"kept"])
        initial.markup.usage = "The letter indicates the selected seat."
        try model.commitTaskSurface(initial,id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        let script = """
        const output=document.querySelector('output'), copy=document.querySelector('#copy');
        if (window.webkit?.messageHandlers?.card || window.webkit?.messageHandlers?.app) throw Error();
        function paint(){output.textContent=state.seat;copy.dataset.copy=state.seat}
        document.querySelector('canvas').onclick=e=>{save({seat:e.offsetX>60?'B':'A'});paint()};
        paint();
        """
        let proposal: [String:Any] = [
            "html":"<canvas width='120' height='34' style='background:#ccc'></canvas><output></output><button id='copy'>Copy</button>",
            "script":script, "valueKey":"seat", "testState":["seat":"A"],
            "checks":[["selector":"canvas","x":0.8,"expect":["seat":"B"],"text":"B"] as [String:Any],
                      ["selector":"#copy","copied":"B"]]
        ]
        let run = RequestRun(model:model,submission:GoalSubmission(request:"Make the selection visual",history:[]))
        run.context = TaskRequestContext(input:"Make the selection visual",receivedAt:.now,startPolicy:.interfaceFirst,
            submittedTaskID:id,owner:.workspace(id))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.activeTaskID = id
            agent.nativeRequestActive = true
            agent.currentRequest = "Make the selection visual"
            model.settings.main.vision = true
            agent.requestConnection = model.settings.mainConnection
            for draft in [["markup": ["html": "<strong>Draft</strong>"] as [String: Any]], ["app": proposal]] {
                let preview = try await agent.execute("preview_card", draft)
                guard let encoded = preview["image"] as? String, let bytes = Data(base64Encoded: encoded),
                      NSImage(data: bytes) != nil else { throw AppError.message("Expected a rendered draft") }
                try require(preview["published"] as? Bool == false && agent.lastToolVerification == nil &&
                    !agent.taskSurfaceReady && run.publishedViewIDs.isEmpty && model.work.view(id)?.selected == key &&
                    model.work.artifact(key)?.values == initial.state, "A preview returns pixels without publishing, changing data or completing the goal")
            }
            do {
                _ = try await agent.execute("preview_card", ["markup": ["html": "<p>private@example.com</p>"]])
                throw AppError.message("A sensitive preview escaped")
            } catch let withheld as ToolArgumentError {
                _ = try await agent.recoverOrPause(withheld,tool:"preview_card",arguments:[:])
                try require(!agent.recovery.replanned,"An unavailable optional preview does not consume the edit's repair")
            }
            model.settings.main.vision = false
            agent.requestConnection = model.settings.mainConnection
            try require(!agent.offeredTools(for: agent.requestIntent).contains {
                ($0["function"] as? [String: Any])?["name"] as? String == "preview_card"
            }, "A text-only request does not advertise visual preview")
            agent.requestConnection = nil
            agent.interfaceTicket = model.beginTaskRevision(id,.interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }
            @MainActor func publish(_ app: [String:Any]) async throws {
                let args = try ToolContract.arguments("present_ui",["title":"Seats","patch":true,"app":app])
                _ = try await agent.executeWorkspaceTool("present_ui",args,revision:agent.steeringRevision)
            }
            for invalid in ["void 0",script.replacingOccurrences(of:"copy.dataset.copy=state.seat",with:"copy.dataset.copy='wrong'"),
                            script + "\nsave({alien:'no'})"] {
                var bad = proposal
                bad["script"] = invalid
                var failed = false
                do { try await publish(bad) } catch let e as ToolArgumentError {
                    failed = e.path == "$.app.checks"
                    if !agent.recovery.replanned {
                        _ = try await agent.recoverOrPause(e,tool:"present_ui",arguments:["app":bad])
                    }
                }
                try require(failed && model.work.artifact(key)?.values == initial.state && model.work.design(key)?.markup?.program == nil,
                            "Reject broken control, wrong copy or invalid write before publication")
            }
            let draft = try ToolContract.arguments("present_ui",["title":"Seats","app":proposal,"preview":true])
            let preview = try await agent.executeWorkspaceTool("present_ui",draft,revision:agent.steeringRevision)
            try require(preview["image"] is String && model.work.design(key)?.markup?.program == nil,
                        "Draft preview returns rendered pixels without publishing")
            try await publish(proposal)
            try require(agent.recovery.definitionFailures == 1 && run.choice == nil &&
                        model.work.design(key)?.markup?.program?.script == script,
                        "Withheld preview, rejected script and corrected publication need no retry click")
        }
        try require(model.work.view(id)?.selected == key && model.work.artifact(key)?.values == initial.state,
                    "The original artifact survives upgrade and verification does not commit sample clicks")
        let view = NSHostingView(rootView:GoalProtocolCheck.Detail(model:model,id:id))
        panel.contentView = view
        view.frame = NSRect(x:0,y:0,width:300,height:220)
        view.layoutSubtreeIfNeeded()
        try await wait("Initial selection") {
            guard let web = GoalProtocolCheck.web(view) else { return false }
            return try await web.evaluateJavaScript("document.querySelector('output')?.textContent === 'A'") as? Bool == true
        }
        guard let web = GoalProtocolCheck.web(view) else { throw PipelineFailure.execution }
        _ = try await web.evaluateJavaScript("document.querySelector('canvas').dispatchEvent(new MouseEvent('click',{bubbles:true,clientX:105,clientY:20}))")
        try await wait("Click persistence") { model.work.artifact(key)?.values["seat"] == "B" }
        let restored = AppModel(defaults:defaults)
        defer { restored.taskClock?.invalidate(); restored.taskRuntime.stopAll() }
        try restored.projectWorkView(id)
        let reopen = NSHostingView(rootView:GoalProtocolCheck.Detail(model:restored,id:id))
        reopen.frame = view.frame
        reopen.layoutSubtreeIfNeeded()
        try await wait("Reopening") {
            guard let web = GoalProtocolCheck.web(reopen) else { return false }
            return try await web.evaluateJavaScript("document.querySelector('output')?.textContent === 'B'") as? Bool == true
        }
        try require(restored.work.artifact(key)?.values["memo"] == "kept", "Clicking a canvas updates saved state and restores the selection after reopening")
        try require(restored.work.view(id)?.markup?.usage == initial.markup.usage,
                    "Upgrading a tool preserves its instructions on reopening when the edit omits them")
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.interfaceTicket = model.beginTaskRevision(id,.interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }
            @MainActor func call(_ name:String, _ args:[String:Any]) async throws -> [String:Any] {
                try await agent.executeWorkspaceTool(name,ToolContract.arguments(name,args),revision:agent.steeringRevision)
            }
            let preview = try await call("control_task",["operation":"preview"])
            try require((preview["text"] as? String)?.contains("A") == true && model.work.artifact(key)?.values["seat"] == "B",
                        "Preview uses the fixed starting position after real interactions")
            let edits = [["part":"html","find":"Copy","replace":"Duplicate"]]
            let style = "button { border-radius: 12px }"
            let before = model.work.view(id)?.markup?.program
            let candidate = try await call("present_ui",["title":"Seats","appEdit":["css":style],"preview":true])
            try require(candidate["published"] as? Bool == false && model.work.view(id)?.markup?.program == before,
                        "Previewing a section replacement leaves the existing app untouched")
            let revisedHelp = "Select a seat and use Copy to copy its letter."
            _ = try await call("present_ui",["title":"Seats","usage":revisedHelp,"appEdit":["edits":edits,"css":style] as [String:Any]])
            try require(model.work.view(id)?.markup?.usage == revisedHelp, "An edit can update instructions alongside a control")
            try require(model.work.view(id)?.markup?.program?.css == style, "A whole stylesheet can change alongside a precise HTML edit")
            var stale = false
            do { _ = try await call("present_ui",["title":"Seats","appEdit":["edits":edits]]) }
            catch let error as ToolArgumentError { stale = error.path == "$.appEdit.edits[0].find" && error.reasonCode == "fragment_missing" }
            try require(stale && model.work.artifact(key)?.values["seat"] == "B",
                        "A precise code edit preserves user state and a stale edit cannot overwrite it")
            _ = try await call("present_ui",["title":"Seats","restorePrevious":true])
            try require(model.work.view(id)?.markup?.usage == initial.markup.usage,
                        "Rolling back a control restores the instructions that match it")
            try require(model.work.artifact(key)?.values["seat"] == "B" &&
                        model.work.view(id)?.markup?.program?.html == proposal["html"] as? String,
                        "Restoring an earlier program runs its checks from the fixture without resetting a user's selection")
            let steps: [[String:Any]] = [["selector":"canvas","x":0.15,"expect":["seat":"A"]]]
            let receipt = try await call("control_task",["operation":"interact","steps":steps])
            try require(receipt["verified"] as? Bool == true && receipt["image"] == nil &&
                        model.work.artifact(key)?.values == initial.state,
                        "An agent gesture commits to the same artifact without returning private values")
            try await wait("Mounted agent change") {
                view.layoutSubtreeIfNeeded()
                guard let current = GoalProtocolCheck.web(view) else { return false }
                return try await current.evaluateJavaScript("document.querySelector('output')?.textContent === 'A'") as? Bool == true
            }
        }
        let hostID = UUID()
        let sourceID = try model.work.retain(title:"Reading",values:["sample":"12"],definition:WorkDefinition(),design:WorkDesign(),goalID:nil)
        let program = CardProgram(html:"<input data-field='word'><button data-action='apply'>Apply</button><output></output><span></span>",
            script:"function paint(){document.querySelector('output').textContent=state.length;document.querySelector('span').textContent=state.reading} paint(); onUpdate(paint)",valueKey:"length",height:420,
            checks:[.init(selector:"button")],testState:["length":"0","word":"","reading":"7"],
            sources:[ResultBinding(name:"reading",result:sourceID,key:"sample")], live:true)
        let host = TaskSurface(title:"Measure",markup:try program.markup(),fields:["word"],
            actions:[.init(id:"apply",kind:.code,code:"return {state:{length:String(input.word.length)}}")],
            state:["length":"0","word":""])
        try await CardAppProbe.verify(host)
        try model.commitTaskSurface(host,id:hostID,ticket:nil)
        let mounted = NSHostingView(rootView:GoalProtocolCheck.Detail(model:model,id:hostID))
        panel.contentView = mounted
        panel.setContentSize(NSSize(width:300,height:420))
        mounted.frame = NSRect(x:0,y:0,width:300,height:420)
        mounted.layoutSubtreeIfNeeded()
        try await wait("Host initial") {
            guard let current = GoalProtocolCheck.web(mounted) else { return false }
            return try await current.evaluateJavaScript("document.querySelector('output')?.textContent === '0'") as? Bool == true
        }
        guard let current = GoalProtocolCheck.web(mounted) else { throw PipelineFailure.execution }
        _ = try await current.evaluateJavaScript("document.querySelector('input').value='piano'")
        try await CardAppProbe.click(current, "button")
        try await wait("Host action persistence") { model.sideTasks.first(where: { $0.id == hostID })?.taskSurface?.state["length"] == "5" }
        try await wait("Host action refresh") {
            mounted.layoutSubtreeIfNeeded()
            guard let refreshed = GoalProtocolCheck.web(mounted) else { return false }
            return try await refreshed.evaluateJavaScript("document.querySelector('output')?.textContent === '5'") as? Bool == true
        }
        try require(try host.validated().markup.height == 420, "A registered host action receives the field and refreshes the mounted app")
        guard let source = model.work.artifact(sourceID), model.work.update(sourceID,expecting:source.revision,{ $0.values["sample"] = "42" })
        else { throw PipelineFailure.execution }
        model.projectWorkResult(sourceID)
        try await wait("Source refresh") {
            mounted.layoutSubtreeIfNeeded()
            guard let refreshed = GoalProtocolCheck.web(mounted) else { return false }
            return try await refreshed.evaluateJavaScript("document.querySelector('span')?.textContent === '42'") as? Bool == true
        }
        let confidential = ResultBinding(name:"data",result:key,key:"memo")
        try require(GoalProtocolCheck.web(mounted) === current, "Computation and a live source update the same document")
        try require((try? confidential.resolve(in:model.work)) == nil && model.work.artifact(sourceID)?.values["sample"] == "42",
                    "A mounted card follows a public source and cannot bind another app's private state")
        try await liveApp(model, panel:panel, defaults:defaults)
        results.append("Streaming, history, isolation, cancellation and draft retention work in a mounted app")
        results.append("A verified shortcut submits exact fields. Enter bound to stop, missing outcomes and stale inputs fail.")
        results += try await concurrentSaves(model, defaults: defaults)
        return results
    }

    private static func authoredPresentation(_ panel: NSPanel, model: AppModel, defaults: UserDefaults) async throws {
        let raw = CardMarkup(html:"""
            <button data-action="sound" title="音量" aria-label="切换声音">声音</button>
            <button data-action="next" data-bind="toggleLabel"></button>
            """,compactHTML:"<strong data-bind='title'></strong>",css:"")
        let page: [String:Any] = ["hasMedia":true, "mediaPrimary":true]
        let plan = try SurfacePlan(components:[],width:300,height:180,markup:raw,actions:[
            .init(id:"sound",binding:.init(action:"media",operation:"toggleMute")),
            .init(id:"next",binding:.init(action:"media",operation:"next"))
        ]).validated(observation:page)
        guard plan.actions?.last?.binding.operation == "next" else {
            throw AppError.message("A displayed label changed the registered operation")
        }
        let web = WKWebView(frame: panel.contentView?.bounds ?? panel.frame)
        panel.contentView = web
        defer { panel.contentView = nil; web.stopLoading() }
        let state = HTMLCardView.renderState(["mediaMuted":"true","toggleLabel":"播放"],compact:false,formMode:false,
                                            mediaActions:["sound":"toggleMute"])
        web.loadHTMLString(HTMLCardView.document(fragment:raw.html,css:"",initialState:state),baseURL:nil)
        try await GoalProtocolCheck.waitFor { !web.isLoading }
        guard try await web.evaluateJavaScript("""
          (()=>{const b=document.querySelector('[data-action=sound]');
            return b.textContent==='声音' && b.title==='音量' && b.getAttribute('aria-label')==='切换声音'
              && b.dataset.muted==='true' && document.querySelector('[data-action=next]').textContent==='播放'})()
          """) as? Bool == true else { throw AppError.message("Media state replaced authored content") }

        var spec = APIDataSpec(url:"https://example.org/workshop",fields:[
            .init(key:"temperature",label:"Temperature",pointer:"/temp"),
            .init(key:"humidity",label:"Humidity",pointer:"/humidity")])
        spec.card = .init(kind:.reading,primaryKey:"temperature",subject:"Workshop")
        let custom = CardMarkup(html:"<output data-bind='temperature'></output>",
                                compactHTML:"<span data-bind='humidity'></span>",css:"output{color:teal}")
        let surface = try spec.surface(title:"Workshop",state:["temperature":"21","humidity":"40"],proposed:custom)
        guard surface.markup.hasSameDesign(as:custom), surface.apiData?.customLayout == true else {
            throw AppError.message("The data provider replaced a custom capsule or added a footer")
        }
        let values = ["temperature":"21","humidity":"40"]
        let original = try model.retainWorkResult(title:"Workshop",values:values,spec:spec,markup:custom)
        let sibling = try model.retainWorkResult(title:"Workshop display",values:values,spec:spec)
        let restored = WorkRepository(defaults:defaults)
        guard sibling != original, restored.design(original)?.markup?.hasSameDesign(as:custom) == true,
              restored.design(sibling)?.markup == nil, let artifact = restored.artifact(original),
              try model.workSurface(artifact).markup.hasSameDesign(as:custom) else {
            throw AppError.message("A new layout for the same source overwrote an independent result")
        }
        var invalid = custom
        invalid.html = "<output data-bind='missing'></output>"
        do {
            _ = try spec.surface(title:"Workshop",state:["temperature":"21","humidity":"40"],proposed:invalid)
            throw AppError.message("An invalid binding silently saved a default layout")
        } catch is ToolArgumentError {}
    }

    private static func formKeys(_ panel: NSPanel) async throws {
        let coordinator = HTMLCardView.Coordinator()
        var actions = [String]()
        coordinator.allowed = ["discard","process"]
        coordinator.action = { name,_ in actions.append(name) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(coordinator,name:"card")
        let web = WKWebView(frame:.zero,configuration:config)
        panel.contentView = web
        defer { panel.contentView = nil; web.stopLoading() }
        let markup = CardMarkup(html:"""
            <input data-field="name"><textarea data-field="input" data-enter="process"></textarea>
            <input type="button" data-action="discard" value="Discard">
            <button hidden data-action="process">Submit</button>
            <span role="button" tabindex="0" data-action="process">Run</span>
            """,css:"")
        try markup.validateModelButton()
        try markup.validateActions(coordinator.allowed,fields:["name","input"])
        let state = HTMLCardView.renderState(["workflowStatus":"Ready","name":"name","input":"sample"],compact:false,formMode:true,interactive:["process"])
        web.loadHTMLString(HTMLCardView.document(fragment:markup.html,css:"",initialState:state),baseURL:nil)
        try await GoalProtocolCheck.waitFor { !web.isLoading }
        _ = try await web.evaluateJavaScript("document.querySelector('[role=button]').click();document.querySelector('input').focus()")
        try CardAppProbe.press(web)
        _ = try await web.evaluateJavaScript("document.querySelector('textarea').focus()")
        try CardAppProbe.press(web)
        try await GoalProtocolCheck.waitFor { !actions.isEmpty }
        try await Task.sleep(for:.milliseconds(90))
        guard actions == ["process"] else { throw AppError.message("Unbound Return or untrusted activation ran a form action: \\(actions)") }
    }

    private static func gestures(_ panel: NSPanel) async throws {
        let session = CardAppSession()
        let web = session.makeView()
        defer { session.invalidate(); panel.contentView = nil }
        panel.contentView = web
        panel.setContentSize(NSSize(width:340,height:260))
        var received = [String]()
        session.action = { action,fields in received.append(action + ":" + (fields["task"] ?? "")) }
        let app = CardProgram(html:"<textarea data-field='task'></textarea><button data-action='submit'>Go</button>",
            script:"""
            const field=document.querySelector('textarea'), go=document.querySelector('button');
            field.onkeydown=e=>{
              field.dataset.key=e.key+':'+e.isTrusted;
              if(e.key==='Enter'&&!e.shiftKey&&!e.isComposing){
                e.preventDefault();go.click();go.click();setTimeout(()=>go.click(),0)
              }
            };
            """,valueKey:"statusText",checks:[.init(selector:"button")])
        session.load(try app.markup(),state:["task":"draft","statusText":"Ready"])
        try await GoalProtocolCheck.waitFor { session.ready }
        _ = try await web.evaluateJavaScript("document.querySelector('textarea').focus()")
        _ = try await web.evaluateJavaScript("""
            const box=document.querySelector('textarea');
            box.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true}));
            document.querySelector('button').click();
            """)
        try CardAppProbe.press(web,flags:.shift)
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("box.dataset.key==='Enter:true' && box.value.includes('\\n')") as? Bool == true
        }
        guard received.isEmpty else { throw AppError.message("A synthetic click or Shift+Enter activated the host") }
        _ = try await web.evaluateJavaScript("box.value='draft';box.dataset.key=''")
        try CardAppProbe.press(web)
        try await GoalProtocolCheck.waitFor { !received.isEmpty }
        try await Task.sleep(for:.milliseconds(120))
        let key = try await web.evaluateJavaScript("document.querySelector('textarea').dataset.key || document.activeElement.tagName") as? String
        guard key == "Enter:true", received == ["submit:draft"] else {
            throw AppError.message("Native Return reached WebKit as \(key ?? "nil"), delivered \(received)")
        }
    }

    private static func dispatchChecks(_ app: CardProgram, surface: TaskSurface) async throws {
        func verify(_ program: CardProgram, _ checks: [CardProgram.Check], rejecting reason: String? = nil) async throws {
            var candidate = surface
            var test = program
            test.checks = checks
            candidate.markup = try test.markup()
            do {
                try await CardAppProbe.verify(candidate)
                if let reason { throw AppError.message(reason) }
            } catch let issue as ToolArgumentError where issue.path == "$.app.checks" && reason != nil {}
        }
        let field = CardProgram.Check(selector:"textarea",value:"Orchid")
        let send = CardProgram.Check(selector:"textarea",key:"Enter",action:"process",submitted:["input":"Orchid"])
        try await verify(app, [field,send])
        var redirected = app
        redirected.script = app.script.replacingOccurrences(of:"'[data-action]'",with:"'[data-stop]'")
        try await verify(redirected, [field,send], rejecting:"Enter stopped the operation instead of invoking the requested action")
        for sample in [nil,"Reply"] as [String?] {
            let reply = CardProgram.Check(selector:"textarea",text:"Reply",key:"Enter",goal:"Receive a reply",sampleProgress:sample)
            try await verify(redirected, [field,reply], rejecting:"Cancellation counted as a reply")
        }
        try await verify(app,[.init(selector:"textarea",value:"typing",goal:"Deliver")],
                         rejecting:"Entering a value alone counted as delivery")
        try await verify(app,[.init(selector:"button[data-action]",expect:["memo":"absent"],text:"never displayed")],
                         rejecting:"A host dispatch skipped the declared state and text checks")
        try await verify(app,[.init(selector:"button[data-action]",text:"Stop")],
                         rejecting:"An existing caption counted as newly rendered output")
        try await verify(app,[field,.init(selector:"textarea",key:"Enter",submitted:["input":"wrong"])],
                         rejecting:"A valid action carried an unexpected value")
        var shortcut = app
        shortcut.html = app.html.replacingOccurrences(of:"<button data-action",with:"<button aria-keyshortcuts='F2' data-action")
        shortcut.script = app.script.replacingOccurrences(of:"e.key==='Enter'",with:"e.key==='F2'")
        try await verify(shortcut,[field,.init(selector:"textarea",text:"Bloom",key:"F2",goal:"Display streamed result",
                                              sampleProgress:"Bloom",action:"process",submitted:["input":"Orchid"])])
    }

    private static func picker(_ view: NSView, _ name: String = "card-model") -> NSPopUpButton? {
        if let control = view as? NSPopUpButton, control.identifier?.rawValue == name { return control }
        for child in view.subviews { if let button = picker(child, name) { return button } }
        return nil
    }

    private static func cardModelSettings() async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        model.settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        model.settings.selectModelProvider(.gpt)
        guard model.settings.defaultCardModel == .luna else { throw PipelineFailure.execution }
        for mode in GPTMode.allCases {
            var saved = model.settings.main
            saved.gptMode = mode
            for choice in CardModel.allCases {
                let route = ModelWorkload.card(choice)
                let endpoint = try route.endpoint(for: saved)
                let payload = try ModelWire.body(endpoint: endpoint, messages: [["role":"user","content":"Fixture"]],
                    tools: [], reasoning: false, requiredTool: nil, budget: .standard)
                var custom = saved
                custom.baseURL = "https://example.invalid/v1"
                guard payload["model"] as? String == (choice == .luna ? "gpt-6-luna" : "gpt-6.2-sol"),
                      payload["service_tier"] as? String == "default", try route.endpoint(for: custom) == custom else {
                    throw AppError.message("Wrong card model for " + choice.title + " in " + mode.rawValue)
                }
            }
        }
        let host = NSHostingView(rootView: SettingsView(model: model, initialTab: 1))
        let panel = NSPanel(contentRect: NSRect(x: -20000, y: -20000, width: 520, height: 710),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil); panel.contentView = nil }
        let name = "default-card-model"
        try await GoalProtocolCheck.waitFor { picker(host, name)?.title == "Luna" }
        for choice in [CardModel.sol, .luna] {
            guard let control = picker(host, name), let menu = control.menu,
                  let item = control.item(withTitle: choice.title) else { throw PipelineFailure.presentation }
            menu.performActionForItem(at: menu.index(of: item))
            try await GoalProtocolCheck.waitFor { picker(host, name)?.title == choice.title }
            guard let save = DebugHarness.accessibleElement("save-model-settings", in: host) else { throw PipelineFailure.presentation }
            _ = save.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
            try await GoalProtocolCheck.waitFor { model.settings.defaultCardModel == choice }
            let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(model.settings))
            guard saved.defaultCardModel == choice, saved.main.gptMode == .performance else { throw PipelineFailure.execution }
        }
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-card-settings.png")
    }

    private static func readingModelChoice(_ panel: NSPanel) async throws {
        let trial = FreshExperiment(), model = trial.model, id = UUID()
        model.settings.main = Endpoint(baseURL: "https://api.openai.com/v1", model: AcceptanceModel.name)
        model.settings.useFast = false
        model.settings.defaultCardModel = .luna
        let launcher = GoalProtocolCheck.launcher(model)
        let prior = CardInference.checkWorkload
        defer {
            CardInference.checkWorkload = prior
            model.readingRequests.cancel(id)
            model.removePresentation(id)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            panel.contentView = nil
            trial.finish()
        }
        var routes = [ModelWorkload]()
        CardInference.checkWorkload = { routes.append($0) }
        model.readingRequests.completionCheck = { _, _ in "Two flights" }
        let request = "Summarize the trip with two flights and a train"
        let mid = model.appendMessage(request, isUser: true, taskID: id)
        _ = model.readingRequests.begin(request, id: id, messageID: mid, intent: .summary, input: .inline)
        try await GoalProtocolCheck.waitFor { model.cardModelSelection(id)?.canUpgrade == true }
        guard let task = model.sideTasks.first(where: { $0.id == id }), let original = model.cardModelSelection(id) else {
            throw PipelineFailure.presentation
        }
        let card = NSHostingView(rootView: ReadingCardView(model: model, task: task))
        card.sizingOptions = []
        panel.contentView = card
        try await GoalProtocolCheck.waitFor { picker(card)?.title == "Luna" }
        model.openTaskConversation(id)
        model.commandUnderstandingCheck = { _ in #"{"action":"readingLayout","target":"t0","fontSize":18}"# }
        try await GoalProtocolCheck.enter("This is too small to read. Enlarge the text.", model: model, launcher: launcher)
        guard model.sideTasks.first(where: { $0.id == id })?.reading?.fontSize == 18,
              model.cardModelSelection(id) == original else { throw AppError.message("Layout feedback changed the model") }
        model.openTaskConversation(id)
        model.commandUnderstandingCheck = { _ in #"{"action":"upgradeCardModel","target":"t0"}"# }
        try await GoalProtocolCheck.enter("The summary left out a whole leg of my journey.", model: model, launcher: launcher)
        try await GoalProtocolCheck.waitFor { picker(card)?.title == "Sol" }
        guard routes == [.card(.luna)] else { throw AppError.message("A model change replayed the reading") }
        do {
            try model.setCardModel(.luna, in: id, expecting: original)
            throw AppError.message("A stale model choice replaced a newer choice")
        } catch PipelineFailure.targetUnavailable {}
        model.readingRequests.submit("Include all connections", id: id)
        try await GoalProtocolCheck.waitFor { model.sideTasks.first(where: { $0.id == id })?.reading?.phase == .complete }
        let restored = try JSONDecoder().decode(ReadingContent.self, from: JSONEncoder().encode(model.sideTasks.first { $0.id == id }?.reading))
        guard restored.cardModel == .sol, routes == [.card(.luna), .card(.sol)] else { throw PipelineFailure.execution }
        try await GoalProtocolCheck.waitFor { picker(card)?.title == "Sol" }
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-model-reading.png")
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "custom")
        try await GoalProtocolCheck.waitFor { picker(card) == nil }
    }

    private static func cardModelProgress(_ panel: NSPanel) async throws {
        let trial = FreshExperiment()
        let model = trial.model
        let id = UUID()
        let previous = CardInference.completionCheck
        let previousRoute = CardInference.checkWorkload
        var routes = [ModelWorkload]()
        CardInference.checkWorkload = { routes.append($0) }
        model.settings.appearance = .light
        model.settings.main = Endpoint(baseURL: "https://api.openai.com/v1", model: AcceptanceModel.name)
        model.settings.defaultCardModel = .luna
        model.settings.useFast = false
        defer {
            CardInference.completionCheck = previous
            CardInference.checkWorkload = previousRoute
            for job in model.workJobs.values { job.cancel() }
            panel.contentView = nil
            trial.finish()
        }
        let plan = ProjectProgram(source: .field, steps: [.init(op: .generate, instruction: "Translate into Chinese")])
        let app = CardProgram(html: """
            <main class="calm-stack"><textarea data-field="input"></textarea>
            <button data-action="process">翻译</button><output></output></main>
            """, script: """
            const out = document.querySelector('output');
            onUpdate(e => { out.textContent = e.phase === 'progress' ? e.text : state.result });
            """, checks: [.init(selector: "button", text: "早安", sampleProgress: "早安")], live: true)
        let surface = TaskSurface(title: "中文翻译工具", markup: try app.markup(), fields: ["input"],
            actions: [.init(workflow: plan, id: "process", kind: .workflow)],
            state: ["input":"", "result":"", "workflowStatus":""])
        let key = try model.commitTaskSurface(surface, id: id, ticket: nil)
        let strip = UserActivityStrip(model: model)
        let shell = UserActivityCheck.mount(model)
        defer { strip.closeDetails(); shell.orderOut(nil); shell.contentView = nil }
        let card = NSHostingView(rootView: FloatingTaskCard(model: model, id: id, pinned: false))
        card.sizingOptions = []
        panel.contentView = card
        card.layoutSubtreeIfNeeded()
        try await GoalProtocolCheck.waitFor {
            guard let web = GoalProtocolCheck.web(card) else { return false }
            return try await web.evaluateJavaScript("!!document.querySelector('button')") as? Bool == true
        }
        guard let web = GoalProtocolCheck.web(card) else { throw PipelineFailure.presentation }
        guard picker(card)?.title == "Luna" else {
            throw AppError.message("Expected a Luna model selector on the expanded card, found " + (picker(card)?.title ?? "no control"))
        }
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-model-card-light.png")
        var inputs = [String](), release = false
        CardInference.completionCheck = { messages, stream in
            inputs.append(messages.last?["content"] as? String ?? "")
            stream?("早")
            while !release { try await Task.sleep(for: .milliseconds(15)) }
            return ["content":"早安"]
        }
        func translate() async throws {
            _ = try await web.evaluateJavaScript("document.querySelector('textarea').value='Good morning'")
            try await CardAppProbe.click(web, "button")
            try await GoalProtocolCheck.waitFor {
                try await web.evaluateJavaScript("document.querySelector('output').textContent === '早'") as? Bool == true
            }
        }
        try await translate()
        try await Task.sleep(for: .milliseconds(320))
        strip.open()
        guard inputs == ["Good morning"], model.commandRuns.isEmpty, !model.commandPanelVisible,
              model.userActivities.isEmpty, !model.showsRequestProgress, strip.details == nil else {
            throw AppError.message("Card AI reached global progress: \(model.userActivities.map(\.detail)), dots=\(model.showsRequestProgress), panel=\(strip.details != nil)")
        }
        let stopID = "stop-card-inference"
        guard DebugHarness.accessibleElement(stopID, in: card) != nil else { throw AppError.message("Missing local stop") }
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-card-inference.png")
        _ = try await web.evaluateJavaScript("document.querySelector('main').insertAdjacentHTML('beforeend','<button data-stop>停止</button>')")
        try await GoalProtocolCheck.waitFor { DebugHarness.accessibleElement(stopID, in: card) == nil }
        _ = try await web.evaluateJavaScript("document.querySelector('[data-stop]').disabled = true")
        try await GoalProtocolCheck.waitFor { DebugHarness.accessibleElement(stopID, in: card) != nil }
        _ = try await web.evaluateJavaScript("document.querySelector('[data-stop]').remove()")
        let launcher = GoalProtocolCheck.launcher(model)
        defer { launcher.commandPanel?.orderOut(nil); launcher.panel.orderOut(nil) }
        model.selectChat(false, restoreFocus: false)
        launcher.shortcut.receive(pressed: true)
        launcher.shortcut.receive(pressed: false)
        model.commandUnderstandingCheck = { _ in #"{"action":"answer","message":"Forty-two."}"# }
        try await GoalProtocolCheck.enter("What is six times seven?", model: model, launcher: launcher)
        for run in model.commandRuns { await run.job?.value }
        guard model.messages.contains(where: { !$0.isUser && $0.text == "Forty-two." }),
              model.workJobs[key] != nil, inputs == ["Good morning"] else {
            throw AppError.message("A shortcut answer did not finish independently of card inference")
        }
        release = true
        try await GoalProtocolCheck.waitFor {
            guard DebugHarness.accessibleElement(stopID, in: card) == nil else { return false }
            return try await web.evaluateJavaScript("document.querySelector('output').textContent === '早安'") as? Bool == true
        }
        guard model.work.artifact(key)?.values["result"] == "早安", model.workJobs[key] == nil, routes == [.card(.luna)] else {
            throw AppError.message("Card did not settle")
        }
        let sibling = UUID()
        let otherKey = try model.commitTaskSurface(surface, id: sibling, ticket: nil)
        model.openTaskConversation(id)
        var offered = false
        model.commandUnderstandingCheck = { turns in
            offered = turns.contains { ($0["content"] as? String)?.contains("upgradeCardModel") == true }
            return #"{"action":"upgradeCardModel","target":"t0"}"#
        }
        try await GoalProtocolCheck.enter("这个输出把原文的意思弄反了", model: model, launcher: launcher)
        try await GoalProtocolCheck.waitFor { picker(card)?.title == "Sol" }
        let saved = WorkRepository(defaults: model.preferences)
        guard offered, saved.artifact(key)?.cardModel == .sol, saved.artifact(otherKey)?.cardModel == nil,
              saved.artifact(key)?.values["result"] == "早安", inputs.count == 1,
              model.settings.defaultCardModel == .luna else {
            throw AppError.message("Feedback must persist on just the chosen card without replaying private inputs")
        }
        model.selectChat(false, restoreFocus: false)
        model.settings.appearance = .dark
        try await Task.sleep(for: .milliseconds(180))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-model-card-dark.png")
        let other = model.directAction("Index", detail: "Running") { try? await Task.sleep(for: .seconds(8)) }
        defer { other.cancel() }
        release = false
        try await translate()
        try await GoalProtocolCheck.waitFor { model.showsRequestProgress }
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard model.userActivities.map(\.title) == ["Index"], let stop = DebugHarness.accessibleElement(stopID, in: card),
              stop.responds(to: press) else { throw AppError.message("Card and global controls were mixed") }
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-card-inference-dark.png")
        _ = stop.perform(press)
        try await GoalProtocolCheck.waitFor { model.workJobs[key] == nil }
        guard model.work.artifact(key)?.status == "Stopped", model.work.artifact(key)?.values["result"] == "早安",
              routes == [.card(.luna),.card(.sol)], !other.isCancelled, model.userActivities.map(\.title) == ["Index"] else {
            throw AppError.message("Local cancellation affected the last result or another request")
        }
        func choose(_ value: String) async throws {
            try await GoalProtocolCheck.waitFor { picker(card)?.isEnabled == true }
            guard let menu = picker(card)?.menu,
                  let index = menu.items.firstIndex(where: { $0.representedObject as? String == value }),
                  menu.items[index].action != nil else { throw AppError.message("Missing model option " + value) }
            menu.performActionForItem(at: index)
            try await Task.sleep(for: .milliseconds(120))
        }
        try await choose("luna")
        model.settings.defaultCardModel = .sol
        try await GoalProtocolCheck.waitFor { picker(card)?.item(at: 1)?.title.contains("Sol") == true }
        guard picker(card)?.title == "Luna", WorkRepository(defaults: model.preferences).artifact(key)?.cardModel == .luna,
              model.cardModelSelection(id)?.canUpgrade == false else { throw AppError.message("A manual Luna choice was lost") }
        try await choose("default")
        guard picker(card)?.title == "Sol", model.work.artifact(key)?.cardModel == nil else { throw PipelineFailure.presentation }
        model.settings.defaultCardModel = .luna
        try await GoalProtocolCheck.waitFor { picker(card)?.title == "Luna" }
        try await choose("sol")
        guard picker(card)?.title == "Sol", model.work.artifact(key)?.cardModel == .sol,
              model.work.artifact(key)?.values["result"] == "早安", inputs.count == 2 else { throw PipelineFailure.presentation }
    }

    private static func liveApp(_ model: AppModel, panel: NSPanel, defaults: UserDefaults) async throws {
        let recipe = ProjectProgram(source:.field,steps:[.init(op:.generate,instruction:"Respond briefly")],
                                  button:"Send",label:"Message",history:true)
        let state = ["input":"", "result":"Ready", "workflowStatus":"Ready", "memo":""]
        let app = CardProgram(html:"""
            <main style="height:100%;display:grid;grid-template-rows:1fr auto auto"><output></output><textarea data-field="input"></textarea><footer>
            <button data-action="process" aria-label="Send" style="width:36px;height:36px;padding:4px"><svg viewBox="0 0 20 20" width="20" height="20"><path d="M10 18V2M3 9L10 2L17 9" fill="none" stroke="currentColor"/></svg></button><button data-stop>Stop</button></footer></main>
            """, script:"""
            const out=document.querySelector('output'), box=document.querySelector('textarea');
            out.textContent=turns.map(t=>t.output).join(' ');
            box.oninput=()=>save({memo:box.value});
            box.onkeydown=e=>{
              if(e.key==='Enter'&&!e.shiftKey&&!e.isComposing){e.preventDefault();document.querySelector('[data-action]').click()}
            };
            onUpdate(e=>{
              if(e.phase==='state')return;
              if(e.phase==='started')window.began=e.runID;
              if(e.phase==='failed')window.problem={...e.error,sameRun:!!e.runID && e.runID===window.began};
              out.dataset.phase=e.phase;
              out.textContent=['completed','failed'].includes(e.phase) ? turns.map(t=>t.output).join(' ') : e.text;
            });
            """, valueKey:"workflowStatus",checks:[.init(selector:"button[data-action]",text:"fictional",sampleProgress:"fictional")],testState:state,live:true)
        let surface = TaskSurface(title:"Exchange",markup:try app.markup(),fields:["input"],
            actions:[.init(workflow:recipe,id:"process",kind:.workflow)],state:state)
        try await CardAppProbe.verify(surface)
        var keyboard = app
        keyboard.checks = [.init(selector:"textarea",value:"Example"),
                           .init(selector:"textarea",text:"Example reply",key:"Enter",sampleProgress:"Example reply")]
        var candidate = surface
        candidate.markup = try keyboard.markup()
        try await CardAppProbe.verify(candidate)
        keyboard.script = keyboard.script.replacingOccurrences(of:"document.querySelector('[data-action]').click()",with:"void 0")
        candidate.markup = try keyboard.markup()
        do {
            try await CardAppProbe.verify(candidate)
            throw AppError.message("A sample reply masked an unconnected Enter key")
        } catch let issue as ToolArgumentError where issue.path == "$.app.checks" {}
        keyboard.script = keyboard.script.replacingOccurrences(of:"e.preventDefault();void 0",with:"return")
        keyboard.html = keyboard.html.replacingOccurrences(of:"<textarea ",with:"<textarea data-enter='process' ")
        candidate.markup = try keyboard.markup()
        try await CardAppProbe.verify(candidate)
        var wrongKey = app
        wrongKey.checks = [.init(selector:"button[data-action]",text:"fictional",key:"Escape",sampleProgress:"fictional")]
        candidate.markup = try wrongKey.markup()
        do {
            try await CardAppProbe.verify(candidate)
            throw AppError.message("A click falsely verified the requested Escape key")
        } catch let issue as ToolArgumentError where issue.path == "$.app.checks" {}
        try await dispatchChecks(app, surface:surface)
        var broken = app
        broken.html = broken.html.replacingOccurrences(of: "<svg", with: "Send a lengthy message with a history of exchanges <svg")
        var clipped = surface
        clipped.markup = try broken.markup()
        do {
            try await CardAppProbe.verify(clipped)
            throw AppError.message("A label taller than its button was accepted")
        } catch let issue as ToolArgumentError where issue.path == "$.app.css" {}
        let id=UUID(), other=UUID()
        for target in [id,other] { try model.commitTaskSurface(surface,id:target,ticket:nil) }
        guard let key=model.work.view(id)?.selected, let second=model.work.view(other)?.selected else { throw PipelineFailure.execution }
        let mounted=NSHostingView(rootView:GoalProtocolCheck.Detail(model:model,id:id))
        panel.contentView=mounted
        mounted.frame=NSRect(x:0,y:0,width:330,height:300)
        mounted.layoutSubtreeIfNeeded()
        try await GoalProtocolCheck.waitFor {
            guard let web=GoalProtocolCheck.web(mounted) else { return false }
            return try await web.evaluateJavaScript("!!document.querySelector('button')") as? Bool == true
        }
        guard let web=GoalProtocolCheck.web(mounted) else { throw PipelineFailure.execution }
        guard try await web.evaluateJavaScript("document.querySelector('button[data-action] svg') !== null && document.querySelector('button[data-action]').innerText.trim()===''") as? Bool == true else {
            throw AppError.message("The app lost its icon or acquired a duplicate send label")
        }
        var inputs=[[String]](), release=false
        let previous=CardInference.completionCheck
        defer {
            CardInference.completionCheck=previous
            for target in [key,second] {
                model.workJobs[target]?.cancel()
                if let output=model.work.artifact(target)?.workflowOutput { model.attachmentStore.discard(output) }
            }
        }
        CardInference.completionCheck = { messages, stream in
            inputs.append(messages.dropFirst().compactMap { $0["content"] as? String })
            stream?("partial")
            while !release { try await Task.sleep(for:.milliseconds(15)) }
            return ["content":"final"]
        }
        func send(keyboard:Bool) async throws {
            _ = try await web.evaluateJavaScript("document.querySelector('textarea').value='one';document.querySelector('textarea').focus()")
            if keyboard { try CardAppProbe.press(web) } else { try await CardAppProbe.click(web,"button svg") }
            try await GoalProtocolCheck.waitFor {
                try await web.evaluateJavaScript("document.querySelector('output').textContent==='partial'") as? Bool == true
            }
        }
        try await send(keyboard:true)
        guard model.userActivities.isEmpty, DebugHarness.accessibleElement("stop-card-inference", in: mounted) == nil else {
            throw AppError.message("A card with its own Stop control also got a global or duplicate control")
        }
        _ = try await web.evaluateJavaScript("""
            const draft=document.querySelector('textarea');draft.value='my draft';draft.focus();draft.setSelectionRange(2,4);
            draft.dispatchEvent(new Event('input'));document.querySelector('button').click();
            """)
        try await GoalProtocolCheck.waitFor { model.work.artifact(key)?.values["memo"]=="my draft" }
        guard inputs.count==1, model.work.artifact(key)?.workflowOutput == nil else { throw AppError.message("Premature commit or duplicate request") }
        release=true
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("document.querySelector('output').textContent==='final' && draft.value==='my draft' && draft.selectionStart===2 && draft.selectionEnd===4") as? Bool == true
        }
        guard GoalProtocolCheck.web(mounted) === web, WorkRepository(defaults:defaults).artifact(key)?.cardHistory == [CardTurn(input:"one",output:"final")] else {
            throw AppError.message("Live app lost its document or history")
        }
        let lastOutput = model.work.artifact(key)?.workflowOutput
        _ = try await web.evaluateJavaScript("draft.value='sk-blocked-example';draft.dispatchEvent(new Event('input'))")
        try await CardAppProbe.click(web,"button svg")
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("document.querySelector('output').dataset.phase==='failed'") as? Bool == true
        }
        guard try await web.evaluateJavaScript("""
              problem.cause==='inputProtection' && problem.inputCategory==='credential' &&
              problem.sameRun && problem.step===1 && !!problem.message &&
              !JSON.stringify(problem).includes('sk-blocked-example') && draft.value==='sk-blocked-example' &&
              document.querySelector('output').textContent==='final'
              """) as? Bool == true, inputs.count == 1, lastOutput != nil,
              model.work.artifact(key)?.workflowOutput == lastOutput else {
            throw AppError.message("Failed card operation lost its safe diagnosis, run ID, draft or previous result")
        }
        release=false
        try await send(keyboard:false)
        try await CardAppProbe.click(web,"[data-stop]")
        try await GoalProtocolCheck.waitFor {
            try await web.evaluateJavaScript("document.querySelector('output').dataset.phase==='cancelled'") as? Bool == true
        }
        guard inputs.last == ["one","final","one"], model.work.artifact(key)?.cardHistory?.count == 1 else {
            throw AppError.message("A cancelled operation changed the next context")
        }
        _ = try await web.evaluateJavaScript("draft.value='next though';draft.focus();draft.setSelectionRange(12,12)")
        try CardAppProbe.press(web,key:"t",code:17)
        do { try await GoalProtocolCheck.waitFor { model.work.draftFields(for:key)["input"] == "next thought" } }
        catch { throw AppError.message("The current input was not captured") }
        let floating = NSHostingView(rootView:FloatingTaskCard(model:model,id:id,pinned:false))
        floating.sizingOptions = []
        panel.contentView = floating
        for size in [NSSize(width:440,height:350),NSSize(width:300,height:180),NSSize(width:190,height:92),NSSize(width:440,height:350)] {
            panel.setContentSize(size)
            floating.layoutSubtreeIfNeeded()
            do { try await GoalProtocolCheck.waitFor {
                guard let next = GoalProtocolCheck.web(floating) else { return false }
                return try await next.evaluateJavaScript("""
                    document.querySelector('textarea')?.value==='next thought' &&
                    document.querySelector('output')?.textContent==='final' &&
                    document.querySelector('button[data-action]')?.getBoundingClientRect().width > 0 &&
                    (innerHeight < 100 || Math.abs(innerHeight -
                      document.querySelector('footer').getBoundingClientRect().bottom - 12) < 2)
                    """) as? Bool == true
            } } catch { throw AppError.message("Draft or history missing at \(size.width) points") }
        }
        guard model.work.view(id)?.selected == key, model.work.draftFields(for:second).isEmpty,
              WorkRepository(defaults:defaults).draftFields(for:key).isEmpty, model.work.artifact(key)?.values["input"] != "next thought" else {
            throw AppError.message("An unsubmitted field escaped its original app")
        }
        release=true
        await model.performWorkAction(viewID:other,action:"process",fields:["input":"independent"])?.value
        guard inputs.last == ["independent"], model.work.artifact(second)?.cardHistory?.first?.input == "independent" else {
            throw AppError.message("Another card received private context")
        }
        guard let liveWeb = GoalProtocolCheck.web(floating) else { throw PipelineFailure.presentation }
        let sent = inputs.count
        let beforeDisabled = model.work.artifact(key)?.revision
        _ = try await liveWeb.evaluateJavaScript("""
            (()=>{const field=document.querySelector('textarea');field.value='unsubmitted';field.disabled=true})()
            """)
        try await CardAppProbe.click(liveWeb,"button[data-action]")
        try await GoalProtocolCheck.waitFor { model.work.artifact(key)?.revision != beforeDisabled && model.workJobs[key] == nil }
        guard inputs.count == sent else { throw AppError.message("A disabled field resent a saved question") }
        guard let active = GoalProtocolCheck.web(floating) else { throw PipelineFailure.presentation }
        _ = try await active.evaluateJavaScript("""
            (()=>{const field=document.querySelector('textarea');field.disabled=false;field.value='new question'})()
            """)
        try await CardAppProbe.click(active,"button[data-action]")
        try await GoalProtocolCheck.waitFor { inputs.count > sent && model.workJobs[key] == nil }
        guard inputs.count == sent + 1, inputs.last == ["one","final","new question"] else {
            throw AppError.message("The next enabled field did not deliver exactly the new question")
        }
        let mirror = UUID()
        _ = try model.presentWork([second],layout:.single,title:"Mirror",destination:mirror)
        let before = inputs.count
        release = false
        guard let first = model.performWorkAction(viewID:other,action:"process",fields:["input":"first submission"]) else {
            throw PipelineFailure.execution
        }
        try await GoalProtocolCheck.waitFor { inputs.count > before }
        let competing = model.performWorkAction(viewID:mirror,action:"process",fields:["input":"different submission"])
        release = true
        await first.value
        guard competing == nil, model.attachmentIssue?.target == mirror, inputs.count == before + 1,
              WorkRepository(defaults:defaults).artifact(second)?.cardHistory?.last?.input == "first submission" else {
            throw AppError.message("An independent submission silently reused another view's operation")
        }
        await model.performWorkAction(viewID:mirror,action:"process",fields:["input":"different submission"])?.value
        guard model.attachmentIssue?.target != mirror, inputs.count == before + 2,
              inputs.last?.last == "different submission" else { throw PipelineFailure.execution }

    }

    private static func concurrentSaves(_ model: AppModel, defaults: UserDefaults) async throws -> [String] {
        let workflow = ProjectProgram(source: .field, steps: [.init(op: .transform, code: "return {state:{text:input.text}}")],
            button: "Apply", label: "Draft", sample: "sample", expected: "sample")
        let state = ["input":"abc", "result":"Ready", "flag":"no"]
        let app = CardProgram(html:"<textarea data-field='input'></textarea><button data-action='process'>Apply</button><button id='flag'>Flag</button>",
            script:"document.getElementById('flag').onclick=()=>save({flag:'yes'})", valueKey:"result",
            checks:[.init(selector:"#flag",expect:["flag":"yes"]),.init(selector:"button[data-action]")], testState:state)
        let surface = TaskSurface(title:"Draft",markup:try app.markup(),fields:["input"],
            actions:[.init(workflow:workflow,id:"process",kind:.workflow)],state:state)
        try await CardAppProbe.verify(surface)
        enum Scenario { case baseline, edited, failed, superseded }
        var results = [String]()
        for scenario in [Scenario.baseline, .edited, .failed, .superseded] {
            let id = UUID()
            try model.commitTaskSurface(surface,id:id,ticket:nil)
            let input = scenario == .failed ? "" : "abc"
            guard let job = model.performWorkAction(viewID:id,action:"process",fields:["input":input]),
                  let view = model.work.view(id), let pending = model.work.artifact(view.selected)
            else { throw PipelineFailure.execution }
            if scenario != .baseline {
                try model.work.saveAppChanges(["flag":"yes"],surface:surface,view:view,item:pending)
                guard let edited = model.work.artifact(view.selected) else { throw PipelineFailure.execution }
                if scenario == .superseded {
                    guard model.work.update(edited.id,expecting:edited.revision,{ $0.status = "Stopped" }) else {
                        throw PipelineFailure.execution
                    }
                }
                guard let latest = model.work.artifact(view.selected) else { throw PipelineFailure.execution }
                try model.work.saveAppChanges(["input":"new draft"],surface:surface,view:view,item:latest)
                model.projectWorkResult(view.selected)
            }
            await job.value
            guard let saved = WorkRepository(defaults:defaults).artifact(view.selected),
                  model.workJobs[view.selected] == nil,
                  saved.values["flag"] == (scenario == .baseline ? "no" : "yes"),
                  saved.values["input"] == (scenario == .baseline ? input : "new draft")
            else { throw AppError.message("The workflow lost a concurrent edit or did not finish.") }
            switch scenario {
            case .baseline, .edited:
                guard let output = saved.workflowOutput else { throw AppError.message("The workflow lost its output.") }
                defer { model.attachmentStore.discard(output) }
                let text = try String(contentsOf:model.attachmentURL(output),encoding:.utf8)
                guard text == input, saved.status == "Ready", saved.issue == nil,
                      model.sideTasks.first(where:{ $0.id == id })?.taskSurface?.state == saved.values
                else { throw AppError.message("The saved output or visible card does not match the submitted work.") }
                results.append(scenario == .baseline ? "A workflow saves its submitted text" :
                    "Workflow output and multiple later card edits survive together on disk and on screen")
            case .failed:
                guard saved.status == "Update unavailable", saved.issue != nil, saved.workflowOutput == nil
                else { throw AppError.message("A concurrent edit hid a failed workflow.") }
                results.append("A failed workflow exits Updating and preserves newer card edits")
            case .superseded:
                guard saved.status == "Stopped", saved.workflowOutput == nil else { throw AppError.message("A stale job committed.") }
                results.append("An intervening non-card revision still invalidates the pending workflow")
            }
        }
        return results
    }
}
#endif
