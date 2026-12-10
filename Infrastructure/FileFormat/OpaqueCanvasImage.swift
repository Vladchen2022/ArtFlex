import CoreGraphics
import Foundation

private final class OpaqueCanvasBufferPointers: @unchecked Sendable {
    let lookup: UnsafePointer<UInt8>
    let source: UnsafePointer<UInt8>
    let destination: UnsafeMutablePointer<UInt8>

    init(
        lookup: UnsafePointer<UInt8>,
        source: UnsafePointer<UInt8>,
        destination: UnsafeMutablePointer<UInt8>
    ) {
        self.lookup = lookup
        self.source = source
        self.destination = destination
    }
}

/// The white-paper rendition shared by quick PNG export and timelapse frames.
enum OpaqueCanvasImage {
    private static let flattenedOpaqueChannelLookup: [UInt8] = {
        var lookup = [UInt8](repeating: 0, count: 256 * 256)
        for alphaByte in 0...255 {
            let alpha = Float(alphaByte) / 255
            let inverseAlpha = 1 - alpha
            for channelByte in 0...255 {
                let sourceLinear = LinearPremultipliedColor.srgbChannelToLinear(
                    Float(channelByte) / 255
                )
                let flattenedSRGB = LinearPremultipliedColor.linearChannelToSRGB(
                    sourceLinear + inverseAlpha
                )
                lookup[(alphaByte << 8) | channelByte] = UInt8(
                    clamping: Int((flattenedSRGB * 255).rounded())
                )
            }
        }
        return lookup
    }()

    static func make(from snapshot: LayerTextureSnapshot) throws -> CGImage {
        let rgbaBytes = try rgbaBytes(snapshot: snapshot)
        let width = snapshot.width
        let height = snapshot.height
        let bytesPerRow = width * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard
            let provider = CGDataProvider(data: Data(rgbaBytes) as CFData),
            let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        else { throw CocoaError(.fileWriteUnknown) }
        return image
    }

    private static func rgbaBytes(snapshot input: LayerTextureSnapshot) throws -> [UInt8] {
        let encoding = input.encoding == .grayscale8 ? .premultipliedBGRA8SRGB : input.encoding
        let snapshot = try input.converted(to: encoding)
        let auditEnabled = PerformanceAuditStore.shared.isRecordingEnabled
        let startedAt = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if auditEnabled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
                PerformanceAuditStore.shared.recordDuration("PNGExporter.transformBGRABytesForPNG", ms: ms)
            }
        }

        let width = snapshot.width
        let height = snapshot.height
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var outputBytes = [UInt8](repeating: 0, count: bytesPerRow * height)

        if snapshot.encoding == .premultipliedRGBA16FloatLinear {
            try snapshot.pixelData.withUnsafeBytes { input in
                for y in 0..<height {
                    for x in 0..<width {
                        let pixel = CanvasPixelCodec.read(input, offset: y * snapshot.bytesPerRow + x * 8,
                            encoding: snapshot.encoding)
                        guard pixel.red.isFinite, pixel.green.isFinite, pixel.blue.isFinite, pixel.alpha.isFinite else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let value = pixel.composited(over: .white).bgra8PremultipliedBytes
                        let i = y * bytesPerRow + x * 4
                        outputBytes[i] = value.red
                        outputBytes[i + 1] = value.green
                        outputBytes[i + 2] = value.blue
                        outputBytes[i + 3] = 255
                    }
                }
            }
            return outputBytes
        }

        Self.flattenedOpaqueChannelLookup.withUnsafeBytes { lookupBuffer in
            snapshot.pixelData.withUnsafeBytes { sourceBuffer in
                outputBytes.withUnsafeMutableBytes { destinationBuffer in
                    guard snapshot.bytesPerRow >= bytesPerRow,
                          sourceBuffer.count >= snapshot.bytesPerRow * height,
                          let lookupBase = lookupBuffer.bindMemory(to: UInt8.self).baseAddress,
                          let sourceBase = sourceBuffer.bindMemory(to: UInt8.self).baseAddress,
                          let destinationBase = destinationBuffer.bindMemory(to: UInt8.self).baseAddress else {
                        return
                    }

                    let pointers = OpaqueCanvasBufferPointers(
                        lookup: UnsafePointer(lookupBase),
                        source: UnsafePointer(sourceBase),
                        destination: destinationBase
                    )
                    let processRow: @Sendable (Int) -> Void = { y in
                        var source = pointers.source.advanced(by: y * snapshot.bytesPerRow)
                        var destination = pointers.destination.advanced(by: y * bytesPerRow)
                        for _ in 0..<width {
                            let alphaIndex = Int(source[3]) << 8
                            destination[0] = pointers.lookup[alphaIndex | Int(source[2])]
                            destination[1] = pointers.lookup[alphaIndex | Int(source[1])]
                            destination[2] = pointers.lookup[alphaIndex | Int(source[0])]
                            destination[3] = 255
                            source = source.advanced(by: bytesPerPixel)
                            destination = destination.advanced(by: bytesPerPixel)
                        }
                    }
                    if width * height >= 512 * 512 {
                        DispatchQueue.concurrentPerform(iterations: height, execute: processRow)
                    } else {
                        for y in 0..<height {
                            processRow(y)
                        }
                    }
                }
            }
        }

        return outputBytes
    }

#if DEBUG
    static func debugFlattenedOpaqueChannel(
        srgbPremultipliedByte: UInt8,
        alphaByte: UInt8
    ) -> UInt8 {
        flattenedOpaqueChannelLookup[(Int(alphaByte) << 8) | Int(srgbPremultipliedByte)]
    }
#endif

}
