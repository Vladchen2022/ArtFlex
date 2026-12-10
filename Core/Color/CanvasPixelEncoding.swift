import Foundation

enum CanvasPixelEncoding: String, Codable, Sendable {
    case premultipliedBGRA8SRGB
    case premultipliedRGBA16FloatLinear
    case grayscale8

    var bytesPerPixel: Int {
        switch self {
        case .premultipliedBGRA8SRGB: 4
        case .premultipliedRGBA16FloatLinear: 8
        case .grayscale8: 1
        }
    }
}

/// The only CPU encoding boundary. Tool colors remain straight sRGB; stored half-floats are
/// linear premultiplied RGBA, matching what Metal samples from existing sRGB textures.
enum CanvasPixelCodec {
    static func read(_ bytes: UnsafeRawBufferPointer, offset: Int, encoding: CanvasPixelEncoding) -> LinearPremultipliedColor {
        switch encoding {
        case .premultipliedBGRA8SRGB:
            return .init(bgraBlue: bytes[offset], green: bytes[offset + 1], red: bytes[offset + 2], alpha: bytes[offset + 3])
        case .grayscale8:
            let value = Float(bytes[offset]) / 255
            return .init(red: value, green: value, blue: value, alpha: 1)
        case .premultipliedRGBA16FloatLinear:
            func channel(_ index: Int) -> Float {
                Float(Float16(bitPattern: UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + index * 2, as: UInt16.self))))
            }
            return .init(red: channel(0), green: channel(1), blue: channel(2), alpha: channel(3))
        }
    }

    static func write(_ color: LinearPremultipliedColor, into bytes: UnsafeMutableRawBufferPointer,
                      offset: Int, encoding: CanvasPixelEncoding) {
        switch encoding {
        case .premultipliedRGBA16FloatLinear:
            for (index, value) in [color.red, color.green, color.blue, color.alpha].enumerated() {
                bytes.storeBytes(of: Float16(value).bitPattern.littleEndian, toByteOffset: offset + index * 2, as: UInt16.self)
            }
        case .premultipliedBGRA8SRGB:
            let value = color.bgra8PremultipliedBytes
            bytes[offset] = value.blue; bytes[offset + 1] = value.green
            bytes[offset + 2] = value.red; bytes[offset + 3] = value.alpha
        case .grayscale8:
            bytes[offset] = UInt8(clamping: Int((min(max(color.red, 0), 1) * 255).rounded()))
        }
    }

    /// PNG, TIFF and the system clipboard use straight sRGB at this boundary.
    static func straightRGBA8(fromCanvasBGRA source: Data, width: Int, height: Int, bytesPerRow: Int) throws -> Data {
        guard width > 0, height > 0, width <= Int.max / 4, bytesPerRow >= width * 4,
              height <= Int.max / bytesPerRow, source.count >= height * bytesPerRow else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var result = Data(count: width * height * 4)
        source.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                for y in 0..<height {
                    for x in 0..<width {
                        let src = y * bytesPerRow + x * 4
                        let dst = (y * width + x) * 4
                        let alpha = input[src + 3]
                        guard alpha > 0 else { continue }
                        output[dst + 3] = alpha
                        for channel in 0..<3 {
                            let encoded = input[src + 2 - channel]
                            if alpha == 255 { output[dst + channel] = encoded; continue }
                            let straight = LinearPremultipliedColor.linearChannel(forSRGBByte: encoded) * 255 / Float(alpha)
                            output[dst + channel] = UInt8(clamping: Int((LinearPremultipliedColor.linearChannelToSRGB(straight) * 255).rounded()))
                        }
                    }
                }
            }
        }
        return result
    }
}
