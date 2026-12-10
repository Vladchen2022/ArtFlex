import Darwin
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

final class PNGExporter {
    private let serializer: LayerTextureSerializer

    init(serializer: LayerTextureSerializer) {
        self.serializer = serializer
    }

    func export(texture: MTLTexture, to fileURL: URL) throws {
        try writePNG(makeImage(texture: texture), to: fileURL)
    }

    func export(snapshot: LayerTextureSnapshot, to fileURL: URL) throws {
        try writePNG(OpaqueCanvasImage.make(from: snapshot), to: fileURL)
    }

    private func makeImage(texture: MTLTexture) throws -> CGImage {
        let auditEnabled = PerformanceAuditStore.shared.isRecordingEnabled
        let startedAt = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if auditEnabled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
                PerformanceAuditStore.shared.recordDuration("PNGExporter.makeFlattenedRGBABytes", ms: ms)
            }
        }

        let snapshot = try serializer.snapshot(texture: texture)
        return try OpaqueCanvasImage.make(from: snapshot)
    }

    private func writePNG(
        _ image: CGImage,
        to fileURL: URL
    ) throws {
        let auditEnabled = PerformanceAuditStore.shared.isRecordingEnabled
        let startedAt = auditEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if auditEnabled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
                PerformanceAuditStore.shared.recordDuration("PNGExporter.writePNG", ms: ms)
            }
        }

        let preparedURL = fileURL.deletingLastPathComponent().appendingPathComponent(".artflex-export-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: preparedURL) }

        guard
            let destination = CGImageDestinationCreateWithURL(
                preparedURL as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            )
        else {
            throw CocoaError(.fileWriteUnknown)
        }

        CGImageDestinationAddImage(destination, image, nil)

        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Publish the completed file in one rename. An encoding or publication error
        // leaves any previous export untouched without keeping a second PNG in RAM.
        try preparedURL.withUnsafeFileSystemRepresentation { source in
            try fileURL.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { throw CocoaError(.fileWriteInvalidFileName) }
                guard Darwin.rename(source, target) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }
}
