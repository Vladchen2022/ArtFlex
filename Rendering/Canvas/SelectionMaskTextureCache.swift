import Foundation
import Metal

/// A renderer owns one entry. New masks get new textures so an earlier command
/// buffer can keep sampling its original selection until the GPU finishes.
final class SelectionMaskTextureCache {
    private var entry: (shape: SelectionShape, size: CanvasSize, texture: MTLTexture)?

    func texture(
        for shape: SelectionShape?,
        canvasSize: CanvasSize,
        allocate: (MTLTextureDescriptor) -> MTLTexture?
    ) -> MTLTexture? {
        guard let shape else {
            entry = nil
            return nil
        }
        if let entry, entry.shape == shape, entry.size == canvasSize { return entry.texture }
        guard let canvas = PixelRegion.canvasBounds(for: canvasSize),
              !canvas.width.multipliedReportingOverflow(by: canvas.height).overflow else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: canvas.width, height: canvas.height, mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = allocate(descriptor) else { return nil }

        if let mask = shape.maskData, mask.canvasWidth == canvas.width, mask.canvasHeight == canvas.height {
            if mask.storageRegion != canvas {
                // Keep global shader coordinates while bounding CPU staging to one stripe.
                let rows = min(canvas.height, 64)
                let zeros = Data(count: canvas.width * rows)
                for y in stride(from: 0, to: canvas.height, by: rows) {
                    Self.upload(zeros, into: texture, region: .init(
                        originX: 0, originY: y, width: canvas.width, height: min(rows, canvas.height - y)
                    ))
                }
            }
            if let region = mask.storageRegion { Self.upload(mask.patch.alphaBytes, into: texture, region: region) }
        } else {
            let bounds = shape.bounds.clamped(to: canvasSize)
            guard bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite else { return nil }
            var bytes = Data(count: canvas.width * canvas.height)
            let xRange = Int(floor(bounds.minX))..<Int(ceil(bounds.maxX))
            let yRange = Int(floor(bounds.minY))..<Int(ceil(bounds.maxY))
            bytes.withUnsafeMutableBytes { raw in
                let pixels = raw.bindMemory(to: UInt8.self)
                for y in yRange {
                    for x in xRange where shape.contains(.init(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
                        pixels[y * canvas.width + x] = 255
                    }
                }
            }
            Self.upload(bytes, into: texture, region: canvas)
        }

        entry = (shape, canvasSize, texture)
        return texture
    }

    private static func upload(_ bytes: Data, into texture: MTLTexture, region: PixelRegion) {
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(region.originX, region.originY, region.width, region.height),
                            mipmapLevel: 0, withBytes: base, bytesPerRow: region.width)
        }
    }
}
