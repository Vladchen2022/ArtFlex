import Foundation
import os

private struct SelectionGeometryOptions {
    var constrainsProportions: Bool
    var drawsFromCenter: Bool
}

/// Both the overlay and the committed shape use the same modifier semantics.
enum SelectionGestureGeometry {
    private static let selectionTraceLogger = Logger(subsystem: "ArtFlex", category: "SelectionTrace")

    static func distanceBetween(_ lhs: CanvasPoint, _ rhs: CanvasPoint) -> Double {
        hypot(lhs.x - rhs.x, lhs.y - rhs.y)
    }

    static func selectionCombineMode(
        for kind: SelectionShapeKind,
        preferred preferredSelectionCombineMode: SelectionCombineMode,
        modifiers: CanvasModifierState
    ) -> SelectionCombineMode {
        guard kind == .lasso || kind == .rectangle || kind == .ellipse else {
            return .replace
        }
        if modifiers.shift, modifiers.option {
            return .intersect
        }
        if modifiers.option {
            return .subtract
        }
        if modifiers.shift {
            return .add
        }
        return preferredSelectionCombineMode
    }

    private static func selectionGeometryOptions(
        modifiers: CanvasModifierState,
        combineMode: SelectionCombineMode
    ) -> SelectionGeometryOptions {
        guard combineMode == .replace else {
            return SelectionGeometryOptions(constrainsProportions: false, drawsFromCenter: false)
        }
        return SelectionGeometryOptions(
            constrainsProportions: modifiers.shift,
            drawsFromCenter: modifiers.control
        )
    }

    static func selectionPreviewShape(
        kind: SelectionShapeKind,
        start: CanvasPoint,
        currentPoint: CanvasPoint,
        existingPoints: [CanvasPoint]?,
        modifiers: CanvasModifierState,
        combineMode: SelectionCombineMode,
        precomputedBounds: CanvasRect? = nil
    ) -> SelectionShape? {
        switch kind {
        case .lasso:
            let points = existingPoints ?? [start]
            guard points.count >= 2 else { return nil }
            if RuntimeDiagnostics.selectionTraceLoggingEnabled,
               points.count == 2 || points.count % 24 == 0 {
                let lastPoint = points.last ?? currentPoint
                let message = "[selectionPreviewShape] pointCount=\(points.count) current=(\(currentPoint.x),\(currentPoint.y)) previewLast=(\(lastPoint.x),\(lastPoint.y))"
                selectionTraceLogger.debug("\(message, privacy: .public)")
                appendSelectionTrace(message)
            }
            return SelectionShape(
                kind: .lasso,
                bounds: precomputedBounds ?? CanvasRect.bounding(points: points),
                pathPoints: points
            )
        case .rectangle, .ellipse:
            let bounds = selectionBounds(
                start: start,
                end: currentPoint,
                options: selectionGeometryOptions(
                    modifiers: modifiers,
                    combineMode: combineMode
                )
            )
            return SelectionShape(
                kind: kind,
                bounds: bounds,
                pathPoints: []
            )
        case .mask, .composite:
            return nil
        }
    }

    static func selectionInput(
        kind: SelectionShapeKind,
        currentStart: CanvasPoint,
        end: CanvasPoint,
        activeLassoRawPoints: [CanvasPoint],
        inProgressShape: SelectionShape?,
        modifiers: CanvasModifierState,
        combineMode: SelectionCombineMode
    ) -> SelectionInputShape {
        switch kind {
        case .lasso:
            let rawPoints = activeLassoRawPoints.isEmpty
                ? (inProgressShape?.pathPoints ?? [currentStart])
                : activeLassoRawPoints
            let points = finalizedLassoPoints(
                rawPoints: rawPoints,
                closingTo: end
            )
            guard points.count >= 3 else {
                return SelectionInputShape(polygonShapes: [], preferredDisplayShape: nil)
            }
            if RuntimeDiagnostics.selectionTraceLoggingEnabled {
                let lastPoint = points.last ?? end
                let message = "[selectionInput] polygonPointCount=\(points.count) end=(\(end.x),\(end.y)) inputLast=(\(lastPoint.x),\(lastPoint.y))"
                selectionTraceLogger.debug("\(message, privacy: .public)")
                appendSelectionTrace(message)
            }
            return SelectionInputShape(
                polygonShapes: [[points.map { CGPoint(x: $0.x, y: $0.y) }]],
                preferredDisplayShape: SelectionShape(
                    kind: .lasso,
                    bounds: CanvasRect.bounding(points: points),
                    pathPoints: points
                )
            )
        case .rectangle, .ellipse:
            let bounds = selectionBounds(
                start: currentStart,
                end: end,
                options: selectionGeometryOptions(
                    modifiers: modifiers,
                    combineMode: combineMode
                )
            )
            guard !bounds.isEmpty else {
                return SelectionInputShape(polygonShapes: [], preferredDisplayShape: nil)
            }

            let outlinePoints = SelectionMaskRasterizer.selectionOutlinePoints(for: kind, bounds: bounds)
            return SelectionInputShape(
                polygonShapes: [outlinePoints],
                preferredDisplayShape: SelectionShape(
                    kind: kind,
                    bounds: bounds,
                    pathPoints: []
                )
            )
        case .mask, .composite:
            return SelectionInputShape(polygonShapes: [], preferredDisplayShape: nil)
        }
    }

    private static func finalizedLassoPoints(
        rawPoints: [CanvasPoint],
        closingTo endPoint: CanvasPoint
    ) -> [CanvasPoint] {
        smoothedClosedLassoPoints(rawPoints: rawPoints, closingTo: endPoint)
    }

    static func expandedBounds(_ current: CanvasRect?, including point: CanvasPoint) -> CanvasRect {
        guard let current else {
            return CanvasRect(origin: point, size: .init(x: 0, y: 0))
        }

        let minX = min(current.minX, point.x)
        let minY = min(current.minY, point.y)
        let maxX = max(current.maxX, point.x)
        let maxY = max(current.maxY, point.y)
        return CanvasRect(
            origin: .init(x: minX, y: minY),
            size: .init(x: maxX - minX, y: maxY - minY)
        )
    }

    private static func selectionBounds(
        start: CanvasPoint,
        end: CanvasPoint,
        options: SelectionGeometryOptions
    ) -> CanvasRect {
        var deltaX = end.x - start.x
        var deltaY = end.y - start.y

        if options.constrainsProportions {
            let side = max(abs(deltaX), abs(deltaY))
            deltaX = signedMagnitude(for: deltaX, fallback: deltaY) * side
            deltaY = signedMagnitude(for: deltaY, fallback: deltaX) * side
        }

        if options.drawsFromCenter {
            return CanvasRect(
                origin: CanvasPoint(
                    x: start.x - abs(deltaX),
                    y: start.y - abs(deltaY)
                ),
                size: CanvasPoint(
                    x: abs(deltaX) * 2,
                    y: abs(deltaY) * 2
                )
            )
        }

        return CanvasRect.fromPoints(
            start,
            CanvasPoint(x: start.x + deltaX, y: start.y + deltaY)
        )
    }

    private static func signedMagnitude(for value: Double, fallback: Double) -> Double {
        if value > 0 { return 1 }
        if value < 0 { return -1 }
        if fallback > 0 { return 1 }
        if fallback < 0 { return -1 }
        return 1
    }
}
