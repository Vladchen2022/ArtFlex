import CoreGraphics
import Foundation

enum CanonicalImageDecoder {
    static func snapshot(from image: CGImage, fittingWithin maximumSize: CanvasSize? = nil,
                         preservesWideGamut: Bool = false) -> LayerTextureSnapshot? {
        guard image.width > 0, image.height > 0 else { return nil }
        var scale = 1.0
        if let maximumSize {
            guard maximumSize.width > 0, maximumSize.height > 0 else { return nil }
            scale = min(1, Double(maximumSize.width) / Double(image.width),
                        Double(maximumSize.height) / Double(image.height))
        }
        let width = max(Int((Double(image.width) * scale).rounded()), 1)
        let height = max(Int((Double(image.height) * scale).rounded()), 1)
        let keepLinear = preservesWideGamut || image.bitsPerComponent > 8 || image.colorSpace?.isWideGamutRGB == true
        if !keepLinear, !image.isMask, [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) {
            return opaqueSnapshot(from: image, width: width, height: height)
        }
        guard width <= Int.max / 8, height <= Int.max / (width * 8),
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let linearStride = width * 8
        let bitmapInfo = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        // Decode in linear light before premultiplication, including ordinary translucent PNGs.
        // For an 8-bit document, convert bands so the temporary float buffer stays bounded.
        let bandHeight = keepLinear ? height : max(1, min(height, 4 * 1024 * 1024 / linearStride))
        var linear = Data(count: linearStride * bandHeight)
        var canonical = keepLinear ? Data() : Data(count: width * height * 4)
        for y in stride(from: 0, to: height, by: bandHeight) {
            let rows = min(bandHeight, height - y)
            let success = linear.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: rows,
                    bitsPerComponent: 16, bytesPerRow: linearStride, space: space, bitmapInfo: bitmapInfo) else { return false }
                context.setBlendMode(.copy)
                context.interpolationQuality = .high
                // CG bitmap memory starts at the top, while its drawing origin is at the bottom.
                context.draw(image, in: CGRect(x: 0, y: y + rows - height, width: width, height: height))
                return true
            }
            guard success else { return nil }
            if !keepLinear {
                linear.withUnsafeBytes { input in
                    canonical.withUnsafeMutableBytes { output in
                        for i in 0..<(width * rows) {
                            let color = CanvasPixelCodec.read(input, offset: i * 8, encoding: .premultipliedRGBA16FloatLinear)
                            CanvasPixelCodec.write(color, into: output, offset: (y * width + i) * 4, encoding: .premultipliedBGRA8SRGB)
                        }
                    }
                }
            }
        }
        return .init(width: width, height: height, bytesPerRow: keepLinear ? linearStride : width * 4,
                     pixelData: keepLinear ? linear : canonical,
                     encoding: keepLinear ? .premultipliedRGBA16FloatLinear : .premultipliedBGRA8SRGB)
    }

    private static func opaqueSnapshot(from image: CGImage, width: Int, height: Int) -> LayerTextureSnapshot? {
        guard width <= Int.max / 4, height <= Int.max / (width * 4),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let rowBytes = width * 4
        var pixels = Data(count: rowBytes * height)
        // For opaque inputs, straight and premultiplied RGB are identical. Core Graphics
        // can convert and resample straight into the canvas byte order.
        let success = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: rowBytes, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard success else { return nil }
        return .init(width: width, height: height, bytesPerRow: rowBytes, pixelData: pixels, encoding: .premultipliedBGRA8SRGB)
    }
}
