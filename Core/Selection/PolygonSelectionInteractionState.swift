import Foundation

enum PolygonSelectionPhase: Sendable {
    case idle
    case building
}

struct PolygonSelectionPreview: Sendable {
    let vertices: [CanvasPoint]
    let hoverPoint: CanvasPoint?
    let closesToFirst: Bool
}

struct PolygonSelectionInteractionState: Sendable {
    var phase: PolygonSelectionPhase = .idle
    var vertices: [CanvasPoint] = []
    var hoverPoint: CanvasPoint?
    var combineMode: SelectionCombineMode = .replace

    var preview: PolygonSelectionPreview? {
        guard phase == .building, !vertices.isEmpty else { return nil }
        let closesToFirst: Bool
        if let hoverPoint, let first = vertices.first, vertices.count >= 3 {
            closesToFirst = hypot(hoverPoint.x - first.x, hoverPoint.y - first.y) <= 12
        } else {
            closesToFirst = false
        }
        return PolygonSelectionPreview(
            vertices: vertices,
            hoverPoint: hoverPoint,
            closesToFirst: closesToFirst
        )
    }
}
