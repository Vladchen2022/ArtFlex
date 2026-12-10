import Foundation

struct ProjectThumbnailEncoder {
    static let maximumDimension = 512

    func encodePNG(
        from snapshot: LayerTextureSnapshot,
        maximumDimension: Int = Self.maximumDimension
    ) throws -> Data {
        let snapshot = try snapshot.converted(to: snapshot.encoding)
        guard maximumDimension > 0 else { throw RasterExportError.invalidOutputDimensions }
        let resize: RasterExportResize
        if max(snapshot.width, snapshot.height) <= maximumDimension {
            resize = .original
        } else {
            let scale = Double(maximumDimension) / Double(max(snapshot.width, snapshot.height))
            resize = .exact(
                width: max(1, Int((Double(snapshot.width) * scale).rounded())),
                height: max(1, Int((Double(snapshot.height) * scale).rounded()))
            )
        }
        return try RasterExporter().encode(
            snapshot: snapshot, options: .init(background: .transparent, resize: resize)
        ).encodedData
    }
}
