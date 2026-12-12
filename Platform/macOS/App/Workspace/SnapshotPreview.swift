import CoreGraphics
import Foundation

enum SnapshotPreview {
    static func snapshotImage(
        from snapshot: LayerTextureSnapshot,
        maxDimension: Int?,
        colorSpace: CGColorSpace = CGColorSpaceCreateDeviceRGB()
    ) -> CGImage? {
        guard snapshot.hasValidPixelLayout else { return nil }
        let (targetWidth, targetHeight) = fittedSnapshotPreviewSize(
            width: snapshot.width,
            height: snapshot.height,
            maxDimension: maxDimension
        )
        let bytesPerPixel = 4
        guard targetWidth <= Int.max / bytesPerPixel,
              targetHeight <= Int.max / (targetWidth * bytesPerPixel) else { return nil }
        let targetBytesPerRow = targetWidth * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: targetHeight * targetBytesPerRow)
        var wasCancelled = false

        snapshot.pixelData.withUnsafeBytes { rawBuffer in
            for targetY in 0..<targetHeight {
                if Task.isCancelled {
                    wasCancelled = true
                    break
                }
                let sourceY = Swift.min((targetY * snapshot.height) / targetHeight, snapshot.height - 1)
                for targetX in 0..<targetWidth {
                    let sourceX = Swift.min((targetX * snapshot.width) / targetWidth, snapshot.width - 1)
                    let sourceOffset = (sourceY * snapshot.bytesPerRow) + (sourceX * snapshot.encoding.bytesPerPixel)
                    let targetOffset = (targetY * targetBytesPerRow) + (targetX * bytesPerPixel)
                    let color = CanvasPixelCodec.read(rawBuffer, offset: sourceOffset, encoding: snapshot.encoding).bgra8PremultipliedBytes
                    rgba[targetOffset] = color.red
                    rgba[targetOffset + 1] = color.green
                    rgba[targetOffset + 2] = color.blue
                    rgba[targetOffset + 3] = color.alpha
                }
            }
        }

        guard !wasCancelled else { return nil }

        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else {
            return nil
        }

        return CGImage(
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: targetBytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    static func fittedSnapshotPreviewSize(
        width: Int,
        height: Int,
        maxDimension: Int?
    ) -> (width: Int, height: Int) {
        guard
            let maxDimension,
            maxDimension > 0,
            max(width, height) > maxDimension
        else {
            return (max(1, width), max(1, height))
        }

        let scale = Double(maxDimension) / Double(max(width, height))
        let targetWidth = max(1, Int((Double(width) * scale).rounded()))
        let targetHeight = max(1, Int((Double(height) * scale).rounded()))
        return (targetWidth, targetHeight)
    }
}
