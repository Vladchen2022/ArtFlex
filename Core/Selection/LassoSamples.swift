import Foundation

/// Bounds always include every accepted input point. The live outline may
/// skip intermediate points, but commit must use the full path.
struct LassoSamples {
    private(set) var raw: [CanvasPoint] = []
    private(set) var bounds: CanvasRect?
    private var outline: [CanvasPoint] = []

    mutating func begin(at start: CanvasPoint) {
        raw = [start]
        outline = [start]
        bounds = CanvasRect(origin: start, size: .init(x: 0, y: 0))
    }

    mutating func append<S: Sequence>(_ samples: S, start: CanvasPoint, displayScale: Double)
    where S.Element == CanvasPoint {
        if raw.isEmpty { begin(at: start) }
        let spacing = max(4 / max(displayScale, 0.000_001), 1)
        for point in samples where raw.last != point {
            raw.append(point)
            bounds = SelectionGestureGeometry.expandedBounds(bounds, including: point)
            if let last = outline.last, SelectionGestureGeometry.distanceBetween(last, point) < spacing { continue }
            outline.append(point)
        }
    }

    func preview(endingAt point: CanvasPoint) -> [CanvasPoint] {
        guard outline.last != point else { return outline }
        return outline + [point]
    }
}
