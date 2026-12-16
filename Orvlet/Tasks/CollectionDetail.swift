import SwiftUI
import ImageIO

/// Only the program is persisted. Its input and drawing stay local to one tile.
struct CollectionDetail: Codable, Equatable {
    enum Source: String, Codable { case image, text, metadata }
    let source: Source
    let height: Int
    let draw: String

    static let guide = """
    Optional detail below each matching file, refreshed for current and future items. draw is a synchronous JS function body, local only, no DOM, network or state. Draw on a 160 by height plane, top left origin. Call rect(x,y,w,h,color), dot(x,y,r,color), line(x1,y1,x2,y2,color,width), path([[x,y],...],color,width), text(x,baseline,string,color,size). Use #RRGGBB or ink, muted, accent. Read real input: source image requires input.rgba (flat array of sRGB bytes, four per sampled pixel, row major, input.width and input.height up to 96); text requires input.text (eligible UTF-8 up to 64 KiB); metadata supplies input.name and input.size in bytes. Keep all marks inside the plane. Omit for layout-only changes.
    """
    static var schema: [String:Any] {
        ["type":"object","description":guide,"required":["source","height","draw"],
         "properties":["source":["type":"string","enum":["image","text","metadata"]] as [String:Any],
                       "height":["type":"integer","minimum":12,"maximum":96] as [String:Any],
                       "draw":["type":"string","minLength":1,"maxLength":12000] as [String:Any]]]
    }

    func accepts(_ item: LocalAttachment) -> Bool {
        switch source {
        case .image: return item.isImage
        case .text: return !item.isImage && item.textHandle != nil
        case .metadata: return true
        }
    }

    private nonisolated struct Sample: Sendable {
        let width: Int
        let height: Int
        let rgba: [UInt8]
    }

    @concurrent private static func sample(_ url: URL, version:FileVersion?) async throws -> Sample {
        try version?.check(url)
        try Task.checkCancellation()
        guard let image = attachmentImage(url,pixels:96),
              let space = CGColorSpace(name:CGColorSpace.sRGB),
              let canvas = CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,
                  bytesPerRow:image.width*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = canvas.data else { throw PipelineFailure.presentation }
        canvas.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
        var rgba = withExtendedLifetime(canvas) {
            Array(UnsafeBufferPointer(start:bytes.assumingMemoryBound(to:UInt8.self),count:image.width*image.height*4))
        }
        for i in stride(from:0,to:rgba.count,by:4) where rgba[i+3] > 0 && rgba[i+3] < 255 {
            for n in i..<(i+3) { rgba[n] = UInt8(clamping:Int(rgba[n])*255/Int(rgba[i+3])) }
        }
        return Sample(width:image.width,height:image.height,rgba:rgba)
    }

    func render(_ item: LocalAttachment, model: AppModel) async throws -> [Mark] {
        guard accepts(item) else { throw PipelineFailure.targetUnavailable }
        let url = try model.attachmentURL(item)
        let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize
        var values:[String:Any] = ["name":item.name,"size":size ?? item.version?.size ?? 0]
        switch source {
        case .image:
            let sample = try await Self.sample(url,version:item.version)
            values["rgba"] = sample.rgba
            values["width"] = sample.width
            values["height"] = sample.height
        case .text:
            try item.version?.check(url)
            guard let text = model.textAttachments([item]).values.first else { throw PipelineFailure.targetUnavailable }
            values["text"] = text
        case .metadata: break
        }
        return try await marks(values,worker:model.taskCode)
    }

    func check(worker:TaskCodeRuntime) async throws {
        var sample:[String:Any] = ["name":"sample.txt","size":12]
        switch source {
        case .image:
            sample = ["name":"sample.png","size":483,"width":16,"height":12,
                      "rgba":(0..<192).flatMap { i in [i,(3*i)%256,255-i,255] }] as [String:Any]
        case .text: sample["text"] = "12\n15\n8\n"
        case .metadata: break
        }
        do { _ = try await marks(sample,worker:worker) }
        catch is CancellationError { throw CancellationError() }
        catch { throw ToolArgumentError(path:"$.fileView.detail.draw",issue:"Draw visible marks from the supplied input. " + String(error.localizedDescription.prefix(320))) }
    }

    func validate(for target:UUID?, model:AppModel) async throws {
        let files = target.map { model.attachments(for:$0) } ?? []
        if let target, let run = RequestRun.current, run.submittedDraft?.localFileSource == target,
           !files.isEmpty, run.localFiles != files {
            throw PipelineFailure.targetUnavailable
        }
        try await check(worker:model.taskCode)
        for item in files where accepts(item) {
            try Task.checkCancellation()
            guard let target, model.attachments(for:target).contains(item) else { throw PipelineFailure.targetUnavailable }
            do { _ = try await render(item,model:model) }
            catch is CancellationError { throw CancellationError() }
            catch {
                // A worker exception can contain private input. Only the fixture error may be returned.
                throw ToolArgumentError(path:"$.fileView.detail.draw",issue:"Drawing failed on a local item. Handle varying input sizes and values and draw within the visible area.")
            }
        }
        try Task.checkCancellation()
        if let target, files != model.attachments(for:target) { throw PipelineFailure.targetUnavailable }
    }

    struct Mark {
        let kind: String
        let color: Color
        let size: CGFloat
        let points: [CGFloat]
        let label: String?
        var origin: CGPoint { CGPoint(x:points[0],y:points[1]) }

        var path: Path {
            switch kind {
            case "rect": return Path(CGRect(origin:origin,size:CGSize(width:size,height:points[2])))
            case "dot": return Path(ellipseIn:CGRect(x:origin.x-size,y:origin.y-size,width:2*size,height:2*size))
            default:
                var stroke = Path()
                stroke.move(to:origin)
                for i in stride(from:2,to:points.count,by:2) {
                    stroke.addLine(to:CGPoint(x:points[i],y:points[i+1]))
                }
                return stroke
            }
        }

        func paint(in context:inout GraphicsContext) {
            if let label {
                context.draw(Text(verbatim:label).font(.system(size:size)).foregroundColor(color),
                             at:CGPoint(x:origin.x,y:origin.y-size),anchor:.topLeading)
            } else if kind == "rect" || kind == "dot" {
                context.fill(path,with:.color(color))
            } else {
                context.stroke(path,with:.color(color),lineWidth:size)
            }
        }

        init(_ op:[Any]) throws {
            guard let kind = op[0] as? String, let paint = op[1] as? String,
                  let size = op[2] as? NSNumber, size.doubleValue > 0 else { throw PipelineFailure.presentation }
            self.kind = kind
            self.size = CGFloat(size.doubleValue)
            label = kind == "text" ? op.last as? String : nil
            points = op.dropFirst(3).compactMap { ($0 as? NSNumber).map { CGFloat($0.doubleValue) } }
            switch paint {
            case "ink": color = .primary
            case "muted": color = .secondary
            case "accent": color = .accentColor
            default:
                let hex = paint.dropFirst()
                let full = hex.count == 3 ? hex.map { String(repeating:String($0),count:2) }.joined() : String(hex)
                guard paint.first == "#", full.count == 6, let rgb = UInt32(full,radix:16) else {
                    throw CardScene.invalid("Use a hex color or ink, muted, accent")
                }
                color = Color(.sRGB,red:Double(rgb >> 16)/255,green:Double(rgb >> 8 & 255)/255,blue:Double(rgb & 255)/255)
            }
        }
    }

    private func marks(_ values:[String:Any], worker:TaskCodeRuntime) async throws -> [Mark] {
        let reads = source == .image ? ["rgba"] : source == .text ? ["text"] : []
        let input = RequestObservations.WorkerInput(values:values,sourceNotes:"",requiredReads:reads)
        let scene = try await CardScene.compile(["duration":0,"draw":draw],worker:worker,input:input)
        guard let data = try JSONSerialization.jsonObject(with:Data(scene.geometry.utf8)) as? [String:Any],
              let ops = data["ops"] as? [[Any]], let frame = (data["frames"] as? [[Int]])?.first else {
            throw PipelineFailure.presentation
        }
        let result = try frame.map { try Mark(ops[$0]) }
        let box = CGRect(x:0,y:0,width:160,height:height)
        guard result.contains(where:{ mark in
            if let label = mark.label { return !label.isEmpty && box.insetBy(dx:0,dy:-1).contains(mark.origin) }
            let bounds = mark.path.boundingRect
            return (bounds.width > 0 || bounds.height > 0) && box.intersects(bounds)
        }) else { throw CardScene.invalid("Draw within the visible area") }
        return result
    }
}
