import Foundation
import Metal

/// The command owns the write to a fresh texture. A worker can wait for the
/// completed image while the main actor remains available to the document UI.
struct CanvasCompositeSubmission: @unchecked Sendable {
    let texture: MTLTexture
    fileprivate let command: MTLCommandBuffer

    func completedTexture() throws -> MTLTexture {
        command.waitUntilCompleted()
        guard command.status == .completed else {
            throw command.error ?? CanvasResourceError(message: "图层合成没有完成")
        }
        return texture
    }
}

/// Produces the same full-canvas pixels for export, sampling and destructive edits.
/// Display uses the same input plan and presenter on its own drawable.
final class CanvasCompositeRenderer {
    private let metal: MetalDeviceContext
    private let presenter: StageOneCanvasPresenter

    init(metal: MetalDeviceContext, presenter: StageOneCanvasPresenter) {
        self.metal = metal
        self.presenter = presenter
    }

    func submit(
        _ plan: CanvasCompositeInputPlan,
        size: CanvasSize,
        pixelFormat: MTLPixelFormat
    ) throws -> CanvasCompositeSubmission {
        guard size.width > 0, size.height > 0, plan.entries.allSatisfy({
            $0.input.texture.width == size.width && $0.input.texture.height == size.height
                && $0.input.texture.pixelFormat == pixelFormat
        }) else {
            throw CanvasResourceError(message: "图层资源和画布的尺寸或像素格式不一致")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: size.width, height: size.height, mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        guard let target = metal.device.makeTexture(descriptor: descriptor),
              let command = metal.commandQueue.makeCommandBuffer() else {
            throw CanvasResourceError(message: "无法准备画布合成所需的资源")
        }
        command.label = "ArtFlex document composite"
        let renderPass = MTLRenderPassDescriptor()
        let attachment = renderPass.colorAttachments[0]!
        attachment.texture = target
        attachment.loadAction = .clear
        attachment.storeAction = .store
        attachment.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        let encoded = presenter.encode(layerInputs: plan.inputs, into: renderPass, commandBuffer: command)
        command.commit()
        guard encoded else {
            throw CanvasResourceError(message: "无法完成图层合成，画布内容已保留")
        }
        return CanvasCompositeSubmission(texture: target, command: command)
    }
}
