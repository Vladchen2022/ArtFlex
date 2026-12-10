import Foundation

let straightLineDefaultThicknessDeadZoneScreenDistance: Double = 50

func straightLineThicknessDeadZoneCanvasDistance(
    screenDistance: Double = straightLineDefaultThicknessDeadZoneScreenDistance,
    actualDisplayScale: Double
) -> Double {
    max(screenDistance / max(actualDisplayScale, 0.000_001), 1)
}

enum StraightLinePhase: Sendable, Equatable {
    case idle
    case drawingLine
    case adjustingThickness
    case pending
}

struct StraightLinePreview: Sendable {
    let pointA: CanvasPoint
    let pointB: CanvasPoint
    let thicknessHandlePoint: CanvasPoint?
    let isPending: Bool
}

struct StraightLineInteractionState: Sendable {
    var phase: StraightLinePhase = .idle
    var pointA: CanvasPoint?
    var pointB: CanvasPoint?
    var lastDragPoint: CanvasPoint?
    var baseBrushSize: Float = 1
    var paintVariationSeed: UInt32?
    var thicknessAdjustmentDeadZone = straightLineDefaultThicknessDeadZoneScreenDistance
    var thicknessDragOrigin: CanvasPoint?
    var thicknessPerpendicularUnit: CanvasPoint?
    var thicknessHandlePoint: CanvasPoint?
    var turnCandidateOrigin: CanvasPoint?
    var turnCandidatePerpendicularUnit: CanvasPoint?

    mutating func begin(
        at point: CanvasPoint,
        brushSize: Float,
        paintVariationSeed: UInt32,
        thicknessAdjustmentDeadZone: Double = straightLineDefaultThicknessDeadZoneScreenDistance
    ) {
        self = StraightLineInteractionState(
            phase: .drawingLine,
            pointA: point,
            pointB: point,
            lastDragPoint: point,
            baseBrushSize: max(brushSize, 1),
            paintVariationSeed: paintVariationSeed,
            thicknessAdjustmentDeadZone: max(thicknessAdjustmentDeadZone, 1)
        )
    }

    @discardableResult
    mutating func updateDrag(to point: CanvasPoint) -> Float? {
        switch phase {
        case .idle, .pending:
            return nil
        case .adjustingThickness:
            guard let origin = thicknessDragOrigin,
                  let perpendicular = thicknessPerpendicularUnit else {
                return nil
            }
            thicknessHandlePoint = point
            lastDragPoint = point
            return Self.adjustedBrushSize(
                baseBrushSize: baseBrushSize,
                origin: origin,
                perpendicularUnit: perpendicular,
                point: point,
                deadZone: thicknessAdjustmentDeadZone
            )
        case .drawingLine:
            guard let pointA, let lastDragPoint else { return nil }

            if let candidateOrigin = turnCandidateOrigin,
               let candidatePerpendicular = turnCandidatePerpendicularUnit {
                return resolveTurnCandidate(
                    at: point,
                    origin: candidateOrigin,
                    perpendicularUnit: candidatePerpendicular
                )
            }

            let lineX = lastDragPoint.x - pointA.x
            let lineY = lastDragPoint.y - pointA.y
            let lineLength = hypot(lineX, lineY)
            let movementX = point.x - lastDragPoint.x
            let movementY = point.y - lastDragPoint.y
            let movementLength = hypot(movementX, movementY)

            if lineLength >= 24, movementLength >= 1 {
                let direction = CanvasPoint(x: lineX / lineLength, y: lineY / lineLength)
                let perpendicular = CanvasPoint(x: -direction.y, y: direction.x)
                let parallelMovement = (movementX * direction.x) + (movementY * direction.y)
                let perpendicularMovement = (movementX * perpendicular.x) + (movementY * perpendicular.y)

                if abs(perpendicularMovement) > max(1, abs(parallelMovement) * 1.35) {
                    turnCandidateOrigin = lastDragPoint
                    turnCandidatePerpendicularUnit = perpendicular
                    self.lastDragPoint = point
                    return resolveTurnCandidate(
                        at: point,
                        origin: lastDragPoint,
                        perpendicularUnit: perpendicular
                    )
                }
            }

            pointB = point
            self.lastDragPoint = point
            return nil
        }
    }

    @discardableResult
    mutating func finishDrag(at point: CanvasPoint) -> Bool {
        switch phase {
        case .idle, .pending:
            return false
        case .drawingLine:
            pointB = turnCandidateOrigin ?? point
            clearTurnCandidate()
        case .adjustingThickness:
            _ = updateDrag(to: point)
        }

        guard let pointA, let pointB, hypot(pointB.x - pointA.x, pointB.y - pointA.y) > 0.5 else {
            self = .init()
            return false
        }
        phase = .pending
        lastDragPoint = nil
        clearTurnCandidate()
        return true
    }

    var preview: StraightLinePreview? {
        guard phase != .idle, let pointA, let pointB else { return nil }
        return StraightLinePreview(
            pointA: pointA,
            pointB: pointB,
            thicknessHandlePoint: thicknessHandlePoint,
            isPending: phase == .pending
        )
    }

    private mutating func resolveTurnCandidate(
        at point: CanvasPoint,
        origin: CanvasPoint,
        perpendicularUnit: CanvasPoint
    ) -> Float? {
        let direction = CanvasPoint(
            x: perpendicularUnit.y,
            y: -perpendicularUnit.x
        )
        let offsetX = point.x - origin.x
        let offsetY = point.y - origin.y
        let parallelDistance = (offsetX * direction.x) + (offsetY * direction.y)
        let perpendicularDistance = (offsetX * perpendicularUnit.x) + (offsetY * perpendicularUnit.y)
        let activationDistance = thicknessAdjustmentDeadZone
        pointB = origin

        if abs(perpendicularDistance) >= activationDistance,
           abs(perpendicularDistance) > abs(parallelDistance) * 1.15 {
            phase = .adjustingThickness
            pointB = origin
            thicknessDragOrigin = origin
            thicknessPerpendicularUnit = perpendicularUnit
            thicknessHandlePoint = point
            lastDragPoint = point
            clearTurnCandidate()
            return Self.adjustedBrushSize(
                baseBrushSize: baseBrushSize,
                origin: origin,
                perpendicularUnit: perpendicularUnit,
                point: point,
                deadZone: activationDistance
            )
        }

        let cancellationDistance = max(12, min(activationDistance * 0.2, 32))
        if abs(parallelDistance) > abs(perpendicularDistance),
           hypot(offsetX, offsetY) >= cancellationDistance {
            pointB = point
            clearTurnCandidate()
        }
        lastDragPoint = point
        return nil
    }

    private mutating func clearTurnCandidate() {
        turnCandidateOrigin = nil
        turnCandidatePerpendicularUnit = nil
    }

    private static func adjustedBrushSize(
        baseBrushSize: Float,
        origin: CanvasPoint,
        perpendicularUnit: CanvasPoint,
        point: CanvasPoint,
        deadZone: Double
    ) -> Float {
        let offsetX = point.x - origin.x
        let offsetY = point.y - origin.y
        let signedDistance = (offsetX * perpendicularUnit.x) + (offsetY * perpendicularUnit.y)
        let effectiveDistance = max(abs(signedDistance) - deadZone, 0)
        let signedEffectiveDistance = signedDistance < 0 ? -effectiveDistance : effectiveDistance
        return min(max(baseBrushSize + Float(signedEffectiveDistance), 1), 1_000)
    }
}
