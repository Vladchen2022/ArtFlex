import Foundation

/// Coverage mixes linear premultiplied pixels, as Metal does when rendering a soft selection.
enum SelectionSnapshotCompositor {
    static func composite(
        base: LayerTextureSnapshot? = nil,
        overlay: LayerTextureSnapshot,
        using mask: SelectionMaskRegion
    ) throws -> LayerTextureSnapshot {
        _ = try overlay.converted(to: overlay.encoding)
        guard overlay.width == mask.width, overlay.height == mask.height,
              mask.alphaBytes.count == mask.width * mask.height else { throw CocoaError(.fileReadCorruptFile) }
        if let base {
            _ = try base.converted(to: base.encoding)
            guard base.width == overlay.width, base.height == overlay.height, base.encoding == overlay.encoding else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        var result = base ?? overlay
        if base == nil { result.pixelData = Data(count: overlay.pixelData.count) }
        let outputStride = result.bytesPerRow
        let pixelSize = overlay.encoding.bytesPerPixel
        mask.withAlphaBytes { coverage in
            overlay.pixelData.withUnsafeBytes { source in
                result.pixelData.withUnsafeMutableBytes { output in
                    guard let src = source.baseAddress, let dst = output.baseAddress else { return }
                    for y in 0..<mask.height {
                        for x in 0..<mask.width {
                            let amount = coverage[y * mask.width + x]
                            guard amount > 0 else { continue }
                            let from = y * overlay.bytesPerRow + x * pixelSize
                            let to = y * outputStride + x * pixelSize
                            if amount == 255 {
                                (dst + to).copyMemory(from: src + from, byteCount: pixelSize)
                                continue
                            }
                            let sourceColor = CanvasPixelCodec.read(source, offset: from, encoding: overlay.encoding)
                            let destination = CanvasPixelCodec.read(UnsafeRawBufferPointer(output), offset: to, encoding: overlay.encoding)
                            let t = Float(amount) / 255
                            let color = LinearPremultipliedColor(red: destination.red + (sourceColor.red - destination.red) * t,
                                green: destination.green + (sourceColor.green - destination.green) * t,
                                blue: destination.blue + (sourceColor.blue - destination.blue) * t,
                                alpha: destination.alpha + (sourceColor.alpha - destination.alpha) * t)
                            CanvasPixelCodec.write(color, into: output, offset: to, encoding: overlay.encoding)
                        }
                    }
                }
            }
        }
        return result
    }
}
