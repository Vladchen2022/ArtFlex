import Foundation
import CoreGraphics
import os

struct SelectionInputShape {
    var polygonShapes: [SelectionPolygonShape]
    var preferredDisplayShape: SelectionShape?
}

extension SelectionInputShape {
    static func commit(
        input: SelectionInputShape,
        canvasSize: CanvasSize,
        mode: SelectionCombineMode,
        baseShape: SelectionShape?
    ) -> SelectionShape? {
        let logger = Logger(subsystem: "ArtFlex", category: "SelectionTrace")
        let incomingPatch = SelectionMaskRasterizer.selectionMaskPatch(
            from: input.polygonShapes,
            canvasSize: canvasSize
        )
        if RuntimeDiagnostics.selectionTraceLoggingEnabled {
            let committedMessage = "[committedSelectionShape] incomingPatchOrigin=(\(incomingPatch.originX),\(incomingPatch.originY)) incomingPatchSize=(\(incomingPatch.width),\(incomingPatch.height)) mode=\(mode.rawValue)"
            logger.debug("\(committedMessage, privacy: .public)")
            appendSelectionTrace(committedMessage)
        }
        guard incomingPatch.width > 0, incomingPatch.height > 0 else {
            return switch mode {
            case .add, .subtract: baseShape
            case .replace, .intersect: nil
            }
        }

        let baseMask = mode == .replace ? nil : SelectionMaskRasterizer.boundedSelectionMask(for: baseShape, canvasSize: canvasSize)
        let resultShape = SelectionMaskCombiner.combineBounded(base: baseMask, incoming: incomingPatch,
            canvasWidth: canvasSize.width, canvasHeight: canvasSize.height, mode: mode)
        guard let resultMaskData = resultShape.maskData else { return nil }
        let resultBounds = resultShape.bounds

        guard !resultBounds.isEmpty else {
            return nil
        }

        let displayComponents: [SelectionShapeComponent]
        if mode == .replace, let preferredDisplayShape = input.preferredDisplayShape {
            displayComponents = [
                SelectionShapeComponent(operation: .add, shape: preferredDisplayShape)
            ]
        } else {
            // Cross-tool combinations may start from a raster-only Magic Wand
            // mask. A vector component list cannot faithfully describe that
            // result (and used to hide the existing mask after lasso commit), so
            // combined results deliberately display their authoritative mask.
            displayComponents = []
        }

        return SelectionShape(
            kind: .mask,
            bounds: resultBounds,
            pathPoints: [],
            maskData: resultMaskData,
            components: displayComponents
        )
    }

}
