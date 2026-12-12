import CoreGraphics
@preconcurrency import Metal

@MainActor
final class WorkspaceLayerThumbnails {
    private let surfaces: StageOneLayerSurfaceStore
    private let queue: MTLCommandQueue
    private let serializer: LayerTextureSerializer
    private let composites: WorkspaceComposites
    private lazy var thumbnailRenderer = try? LayerThumbnailRenderer(device: queue.device)
    private var cache: [LayerID: CGImage] = [:]
    private(set) var revision: UInt64 = 0

    init(surfaces: StageOneLayerSurfaceStore, queue: MTLCommandQueue,
         serializer: LayerTextureSerializer, composites: WorkspaceComposites) {
        self.surfaces = surfaces
        self.queue = queue
        self.serializer = serializer
        self.composites = composites
    }

    func clear() {
        cache.removeAll(keepingCapacity: false)
        revision &+= 1
    }

    func invalidate(_ layerID: LayerID) {
        cache.removeValue(forKey: layerID)
        // Also reject outstanding reads for edits to the same Metal texture.
        revision &+= 1
    }

    func refresh(from previousDocument: ArtDocument, to currentDocument: ArtDocument,
                 invalidated invalidatedLayerIDs: Set<LayerID>?) {
        if let invalidatedLayerIDs {
            for layerID in invalidatedLayerIDs {
                cache.removeValue(forKey: layerID)
            }
        } else {
            let previousLayerByID = Dictionary(uniqueKeysWithValues: previousDocument.layers.map { ($0.id, $0) })
            let currentLayerByID = Dictionary(uniqueKeysWithValues: currentDocument.layers.map { ($0.id, $0) })
            let validLayerIDs = Set(currentLayerByID.keys)
            cache = cache.filter { validLayerIDs.contains($0.key) }
            for layerID in validLayerIDs where previousLayerByID[layerID] != currentLayerByID[layerID] {
                // Visibility, ordering and active selection do not alter an
                // individual layer thumbnail. Mask or adjustment changes do.
                let previous = previousLayerByID[layerID]
                let current = currentLayerByID[layerID]
                if previous?.mask != current?.mask || previous?.adjustment != current?.adjustment {
                    cache.removeValue(forKey: layerID)
                }
            }
        }
        revision &+= 1
    }

    func image(for layerID: LayerID, in document: ArtDocument, maxDimension: Int) async -> CGImage? {
        guard maxDimension > 0, !Task.isCancelled else { return nil }
        let canvas = document.canvasSize
        let size = SnapshotPreview.fittedSnapshotPreviewSize(width: canvas.width, height: canvas.height, maxDimension: maxDimension)
        if let cached = cache[layerID], cached.width == size.width, cached.height == size.height {
            return cached
        }

        guard
            let layer = document.layers.first(where: { $0.id == layerID }),
            let surfaceID = surfaces.surfaceID(for: layerID),
            let contentTexture = surfaces.readTexture(for: surfaceID)
        else {
            return nil
        }

        let usesMaskedComposite = layer.mask?.isEnabled == true
        let texture: MTLTexture
        if usesMaskedComposite {
            guard let composite = try? composites.makeCompositeTexture(
                layers: [layer],
                document: document,
                waitUntilCompleted: false
            ) else { return nil }
            texture = composite
        } else {
            texture = contentTexture
        }

        let capturedRevision = revision
        let pending: DeferredLayerRegionSnapshots
        if let read = try? thumbnailRenderer?.enqueue(texture: texture, width: size.width, height: size.height,
                                                       queue: queue) {
            pending = read
        } else {
            // Compatibility fallback for unavailable compute pipelines and full-size requests.
            guard let read = try? serializer.enqueueRegionSnapshots([
                .init(texture: texture, originX: 0, originY: 0, width: texture.width, height: texture.height)
            ]) else { return nil }
            pending = read
        }
        let image = await Task.detached(priority: .utility) {
            guard let snapshot = try? pending.read().first else { return nil as CGImage? }
            return SnapshotPreview.snapshotImage(from: snapshot, maxDimension: maxDimension)
        }.value
        guard !Task.isCancelled, capturedRevision == revision,
              surfaces.surfaceID(for: layerID) == surfaceID,
              surfaces.readTexture(for: surfaceID) === contentTexture else { return nil }

        if let image {
            cache[layerID] = image
        }
        return image
    }
}
