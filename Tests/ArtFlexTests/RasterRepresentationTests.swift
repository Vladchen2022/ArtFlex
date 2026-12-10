import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import ArtFlex

struct RasterRepresentationTests {
    private func pixel(from png: Data) throws -> [UInt8] {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let address = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: address, count: 4))
    }

    @Test func projectThumbnailMatchesTheTranslucentExport() throws {
        let snapshot = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: 4, pixelData: Data([25, 64, 117, 64]))
        let expected = try RasterExporter().encode(snapshot: snapshot, options: .init(background: .transparent))
        let thumbnail = try ProjectThumbnailEncoder().encodePNG(from: snapshot)
        #expect(try pixel(from: thumbnail) == pixel(from: expected.encodedData))
    }

    @Test(arguments: [Float(0), 0.02, 0.25, 0.89, 1])
    func nativeHalfFloatPNGMatchesReferenceAcrossAlphaAndPaddedCrop(alpha: Float) throws {
        var data = Data(repeating: 0, count: 64)
        data.withUnsafeMutableBytes { bytes in
            CanvasPixelCodec.write(.init(red: 0.19 * alpha, green: 0.54 * alpha, blue: 0.05 * alpha, alpha: alpha),
                                   into: bytes, offset: 40, encoding: .premultipliedRGBA16FloatLinear)
        }
        let snapshot = LayerTextureSnapshot(width: 3, height: 2, bytesPerRow: 32, pixelData: data,
                                           encoding: .premultipliedRGBA16FloatLinear)
        let bounds = RasterExportPixelBounds(originX: 1, originY: 1, width: 1, height: 1)
        let options = RasterExportOptions(background: .transparent)
        let expected = try HighPrecisionRasterExporter.encode(snapshot: snapshot, sourceBounds: bounds, width: 1, height: 1,
                                                               options: options, maximumWorkingSetBytes: 16 * 1024 * 1024)
        let actual = try RasterExporter().encode(snapshot: snapshot, options: options, sourceBounds: bounds)
        let a = try pixel(from: actual.encodedData)
        let b = try pixel(from: expected.encodedData)
        #expect(a[3] == b[3])
        #expect(zip(a, b).allSatisfy { abs(Int($0.0) - Int($0.1)) <= 1 })
    }

    @Test func extremelyNarrowThumbnailKeepsOnePixelInTheShortDimension() throws {
        let snapshot = LayerTextureSnapshot(width: 1, height: 128, bytesPerRow: 4, pixelData: Data(repeating: 255, count: 512))
        let png = try ProjectThumbnailEncoder().encodePNG(from: snapshot, maximumDimension: 8)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 1)
        #expect(image.height == 8)
    }

    @Test func grayscalePixelsUseTheirDeclaredLayoutAndIgnoreRowPadding() throws {
        let gray = LayerTextureSnapshot(width: 1, height: 1, bytesPerRow: 4, pixelData: Data([128, 0, 63, 255]),
                                       encoding: .grayscale8)
        let color = try gray.converted(to: .premultipliedBGRA8SRGB)
        let exporter = RasterExporter()
        let actual = try exporter.encode(snapshot: gray, options: .init())
        let expected = try exporter.encode(snapshot: color, options: .init())
        #expect(try pixel(from: actual.encodedData) == pixel(from: expected.encodedData))
    }
}
