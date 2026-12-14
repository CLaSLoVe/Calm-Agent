#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor enum WorkflowMediaCheck {
    static func run() async throws {
        func decode(_ bytes: Data, _ type: UTType, _ width: Int, _ height: Int) throws -> CGImage {
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let actual = CGImageSourceGetType(source), actual as String == type.identifier,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width == width, image.height == height else { throw AppError.message("Unexpected workflow output format or size") }
            return image
        }
        func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
            guard let sample = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = context.data else { throw AppError.message("Could not inspect the generated pixels") }
            context.setBlendMode(.copy)
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 4))
        }
        let fixture = FreshExperiment()
        defer { fixture.finish() }
        func render(_ images:[Data],_ body:String,jpeg:Bool=false) async throws -> Data {
            var plan = try ProjectAssetChecks.pictures()
            plan.steps[0].code = """
            from PIL import Image
            import sys
            pics=[Image.open(x).convert('RGBA') for x in sys.argv[1:]]
            \(body)
            if \(jpeg ? "True":"False"):
                bg=Image.new('RGB',out.size,'white')
                bg.paste(out,mask=out.getchannel('A'))
                bg.save('out.jpeg',quality=98)
            else: out.save('out.png')
            """
            plan.steps[0].filename = jpeg ? "out.jpeg":"out.png"
            plan.steps[0].checks = [["requirement":"Readable converted image","expression":"im.format=='"+(jpeg ? "JPEG":"PNG")+"'"]]
            return try await plan.run(.images(images),model:fixture.model).data
        }
        func resize(_ input:Data, width:Int, shrink:Bool, jpeg:Bool) async throws -> Data {
            try await render([input],"""
            image=pics[0]
            width=min(\(width),image.width) if \(shrink ? "True":"False") else \(width)
            out=image.resize((width,int(image.height*width/image.width+0.5)))
            """,jpeg:jpeg)
        }
        let images = try WorkflowMedia.probeImages()
        let vertical = try await render(images,"out=Image.new('RGBA',(max(i.width for i in pics),sum(i.height for i in pics)+4))\nout.paste(pics[0],(0,0))\nout.paste(pics[1],(2,pics[0].height+4))")
        let v = try decode(vertical, .png, 12, 24)
        let horizontal = try await render(Array(images.reversed()),"out=Image.new('RGBA',(sum(i.width for i in pics)+2,max(i.height for i in pics)))\nout.paste(pics[0],(0,0))\nout.paste(pics[1],(pics[0].width+2,2))")
        let h = try decode(horizontal, .png, 22, 12)
        guard try pixel(v, x: 6, y: 3) == [255, 0, 0, 255], try pixel(v, x: 6, y: 17) == [0, 0, 255, 255],
              try pixel(v, x: 6, y: 9)[3] == 0, try pixel(h, x: 4, y: 6) == [0, 0, 255, 255],
              try pixel(h, x: 15, y: 6) == [255, 0, 0, 255], try pixel(h, x: 8, y: 6)[3] == 0
        else { throw AppError.message("Joining changed source order, pixels or transparent spacing") }
        _ = try decode(await resize(vertical,width:6,shrink:true,jpeg:false), .png, 6, 12)
        _ = try decode(await resize(vertical,width:35,shrink:false,jpeg:true), .jpeg, 35, 70)
        _ = try decode(await resize(horizontal,width:15,shrink:false,jpeg:false), .png, 15, 8)
        let opaque = try decode(await resize(vertical,width:100,shrink:true,jpeg:true), .jpeg, 12, 24)
        guard try pixel(opaque, x: 6, y: 9).allSatisfy({ $0 > 180 }) else {
            throw AppError.message("Transparent pixels were not composited against white for JPEG")
        }
        for invalid in [Data(), Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8)] {
            do {
                _ = try await resize(invalid,width:100,shrink:true,jpeg:false)
            } catch is AppError { continue }
            throw AppError.message("Non-raster data entered an image operation")
        }
    }
}
#endif
