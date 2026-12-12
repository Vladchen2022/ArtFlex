import Foundation
import Metal

/// The inspector samples floor(destination * sourceSize / outputSize). A bilinear
/// resize or a pixel-center offset would change the location of thin strokes.
@MainActor
final class LayerThumbnailRenderer {
    private let pipeline: MTLComputePipelineState

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        kernel void layerThumbnail(texture2d<half, access::read> source [[texture(0)]],
                                   device half4 *output [[buffer(0)]],
                                   constant uint2 &size [[buffer(1)]],
                                   uint2 position [[thread_position_in_grid]]) {
            if (any(position >= size)) return;
            uint2 pixel = position * uint2(source.get_width(), source.get_height()) / size;
            output[position.y * size.x + position.x] = source.read(pixel);
        }
        """, options: nil)
        guard let function = library.makeFunction(name: "layerThumbnail") else {
            throw CanvasResourceError(message: "无法加载图层缩略图着色器")
        }
        pipeline = try device.makeComputePipelineState(function: function)
    }

    func enqueue(texture: MTLTexture, width: Int, height: Int, queue: MTLCommandQueue) throws -> DeferredLayerRegionSnapshots {
        guard width > 0, height > 0, width <= texture.width, height <= texture.height,
              width <= 1024, height <= 1024 else { throw CocoaError(.coderInvalidValue) }
        let count = width * height * 8
        guard let buffer = queue.device.makeBuffer(length: count, options: .storageModeShared),
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw CocoaError(.fileReadUnknown)
        }
        var size = SIMD2(UInt32(width), UInt32(height))
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setBytes(&size, length: MemoryLayout.size(ofValue: size), index: 1)
        encoder.dispatchThreadgroups(.init(width: (width + 7) / 8, height: (height + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        command.commit()
        return DeferredLayerRegionSnapshots {
            command.waitUntilCompleted()
            guard command.status == .completed else { throw command.error ?? CocoaError(.fileReadUnknown) }
            return [.init(width: width, height: height, bytesPerRow: width * 8,
                pixelData: Data(bytes: buffer.contents(), count: count), encoding: .premultipliedRGBA16FloatLinear)]
        }
    }
}
