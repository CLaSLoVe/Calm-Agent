import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum WorkflowMedia {
    static let batchByteLimit = 128 * 1_024 * 1_024
    private static let maxBytes = 32 * 1_024 * 1_024
    private static let maxEdge = 16_384
    private static let invalidImage = AppError.message("Use a readable, single-frame raster image.")
    private static let tooLarge = AppError.message("The image is too large. Reduce its dimensions or use fewer images.")

    private nonisolated struct Source {
        let source: CGImageSource
        let width: Int
        let height: Int

        init(_ data: Data) throws {
            try Task.checkCancellation()
            guard data.count <= maxBytes else { throw tooLarge }
            let supported: [UTType] = [.png, .jpeg, .heic, .heif, .tiff, .gif, .webP]
            guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let type = CGImageSourceGetType(src), supported.contains(where: { $0.identifier == type as String }),
                  CGImageSourceGetCount(src) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { throw invalidImage }
            guard w <= maxEdge, h <= maxEdge, w * h <= 64_000_000 else { throw tooLarge }
            let rotate = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
            source = src
            width = rotate ? h : w
            height = rotate ? w : h
        }

        func draw(in canvas: CGContext, at rect: CGRect) throws {
            try Task.checkCancellation()
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(max(rect.width, rect.height))
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw invalidImage }
            canvas.draw(image, in: rect)
        }
    }

    private static func render(width: Int, height: Int, jpeg: Bool, draw: (CGContext, CGRect) throws -> Void) throws -> Data {
        try Task.checkCancellation()
        guard width <= maxEdge, height <= maxEdge, width * height <= 20_000_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: (jpeg ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue)
        else { throw tooLarge }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if jpeg {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(rect)
        } else {
            context.clear(rect)
        }
        context.interpolationQuality = .high
        try draw(context, rect)
        try Task.checkCancellation()
        let output = NSMutableData()
        let format: UTType = jpeg ? .jpeg : .png
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { throw CocoaError(.fileWriteUnknown) }
        guard output.length <= maxBytes else { throw tooLarge }
        try Task.checkCancellation()
        return output as Data
    }

    // Pass pixels to the document, without file paths, original metadata or other pasteboard representations.
    @concurrent static func pasteImages(_ inputs: [AttachmentStore.Input]) async throws -> [String] {
        var remaining = maxBytes
        return try inputs.map { input in
            try Task.checkCancellation()
            let data: Data
            switch input {
            case .file(let url) where input.mayBeImage:
                data = try AttachmentStore.fileBytes(url, invalidFile:invalidImage.localizedDescription)
            case .image(let bytes): data = bytes
            case .representations(let options) where input.mayBeImage:
                guard let first=options.first else { throw invalidImage }
                data = first.bytes
            default: throw invalidImage
            }
            let source = try Source(data)
            let png = try render(width:source.width, height:source.height, jpeg:false) { context, rect in
                try source.draw(in:context, at:rect)
            }
            remaining -= png.count
            guard remaining >= 0 else { throw tooLarge }
            return png.base64EncodedString()
        }
    }

    @concurrent static func transformedJPEG(_ data: Data, transform: CGAffineTransform, viewport: CGSize) async throws -> Data {
        let source = try Source(data)
        return try render(width: source.width, height: source.height, jpeg: true) { canvas, rect in
            let scale = min(viewport.width / rect.width, viewport.height / rect.height)
            guard scale > 0 else { throw invalidImage }
            var matrix = transform
            matrix.tx /= scale
            matrix.ty /= scale
            canvas.translateBy(x: rect.midX, y: rect.midY)
            canvas.concatenate(matrix)
            try source.draw(in: canvas, at: rect.offsetBy(dx: -rect.midX, dy: -rect.midY))
        }
    }

    @concurrent static func forInference(_ images: [Data]) async throws -> [Data] {
        guard images.count <= 8 else { throw AppError.message("Send up to 8 images at a time.") }
        var remaining = 8 * 1024 * 1024
        return try images.map { data in
            try Task.checkCancellation()
            let source = try Source(data)
            let scale = min(1, 1600 / Double(max(source.width,source.height)))
            let resized = try render(width:max(1,Int(Double(source.width)*scale)),
                                     height:max(1,Int(Double(source.height)*scale)),jpeg:false) { canvas,rect in
                try source.draw(in:canvas,at:rect)
            }
            remaining -= resized.count
            guard remaining >= 0 else { throw AppError.message("The vision input exceeds 8 MiB. Use fewer or smaller images.") }
            return resized
        }
    }

    static func probeImages() throws -> [Data] {
        try [true, false].map { red in
            try render(width: red ? 12 : 8, height: red ? 8 : 12, jpeg: false) { context, rect in
                context.setFillColor(red: red ? 1 : 0, green: 0, blue: red ? 0 : 1, alpha: 1)
                context.fill(rect)
            }
        }
    }
}
