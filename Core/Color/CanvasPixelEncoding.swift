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

    // The source and table are immutable. Each synchronous worker owns a disjoint output row.
    private struct ConversionBuffers: @unchecked Sendable {
        let source: UnsafePointer<UInt8>
        let destination: UnsafeMutablePointer<UInt8>
        let table: UnsafePointer<UInt8>
    }

    private static let straightChannelLookup: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256 * 256)
        for channel in 0..<256 {
            table[(255 << 8) | channel] = UInt8(channel)
            let linear = LinearPremultipliedColor.linearChannel(forSRGBByte: UInt8(channel))
            for alpha in 1..<255 {
                let straight = linear * 255 / Float(alpha)
                let encoded = LinearPremultipliedColor.linearChannelToSRGB(straight)
                table[(alpha << 8) | channel] = UInt8(clamping: Int((encoded * 255).rounded()))
            }
        }
        return table
    }()

    /// PNG, TIFF and the system clipboard use straight sRGB at this boundary.
    static func straightRGBA8(fromCanvasBGRA source: Data, width: Int, height: Int, bytesPerRow: Int) throws -> Data {
        guard width > 0, height > 0, width <= Int.max / 4, bytesPerRow >= width * 4,
              height <= Int.max / bytesPerRow, source.count >= height * bytesPerRow else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let outputStride = width * 4
        var result = Data(count: outputStride * height)
        straightChannelLookup.withUnsafeBufferPointer { table in
            source.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                    guard let lookup = table.baseAddress,
                          let src = input.bindMemory(to: UInt8.self).baseAddress,
                          let dst = output.bindMemory(to: UInt8.self).baseAddress else { return }
                    let buffers = ConversionBuffers(source: src, destination: dst, table: lookup)
                    let processRow: @Sendable (Int) -> Void = { row in
                        var pixel = buffers.source.advanced(by: row * bytesPerRow)
                        var target = buffers.destination.advanced(by: row * outputStride)
                        for _ in 0..<width {
                            let alpha = pixel[3]
                            let lookup = buffers.table.advanced(by: Int(alpha) << 8)
                            target[0] = lookup[Int(pixel[2])]
                            target[1] = lookup[Int(pixel[1])]
                            target[2] = lookup[Int(pixel[0])]
                            target[3] = alpha
                            pixel = pixel.advanced(by: 4)
                            target = target.advanced(by: 4)
                        }
                    }
                    if height > 1, width * height >= 512 * 512 {
                        DispatchQueue.concurrentPerform(iterations: height, execute: processRow)
                    } else {
                        for row in 0..<height { processRow(row) }
                    }
                }
            }
        }
        return result
    }
}
