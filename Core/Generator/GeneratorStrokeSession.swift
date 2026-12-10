import Foundation

/// Holds the state for one generated stroke. Emits in drawing order, including branches.
struct GeneratorStrokeSession {
    private var state: GeneratorStrokeSessionState

    init(kind: GeneratorKind = .automaticLines) { state = .init(kind: kind) }

    mutating func apply(_ baseStroke: StrokeDescriptor, settings: GeneratorSettings, emit: (StrokeDescriptor) -> Void) {
        Self.generate(baseStroke, settings: settings, state: &state, emit: emit)
    }

    private static func generate(_ baseStroke: StrokeDescriptor, settings: GeneratorSettings,
                                 state: inout GeneratorStrokeSessionState, emit: (StrokeDescriptor) -> Void) {
        var generatorBaseStroke = baseStroke
        generatorBaseStroke.color = baseStroke.color.withAlpha(baseStroke.color.alpha * min(max(settings.opacity, 0.05), 1))
        switch settings.kind {
        case .automaticLines:
            let transformedStroke = makeAutomaticLineStroke(
                from: generatorBaseStroke,
                settings: settings,
                session: &state
            )
            guard !transformedStroke.points.isEmpty else { return }
            emit(transformedStroke)

            if let branchStroke = makeAutomaticLineBranchStroke(
                from: transformedStroke,
                settings: settings,
                session: &state
            ) {
                emit(branchStroke)
            }
            for companionStroke in makeAutomaticLineCompanionStrokes(
                from: transformedStroke,
                settings: settings,
                session: &state
            ) {
                emit(companionStroke)
            }
        case .driftDraw:
            let transformedStroke = makeDriftDrawStroke(
                from: generatorBaseStroke,
                settings: settings,
                session: &state
            )
            guard !transformedStroke.points.isEmpty else { return }
            emit(transformedStroke)
        case .elasticWhip, .tremorTrace, .angularBreaks:
            let transformedStroke = makeLineGeneratorVariantStroke(
                from: generatorBaseStroke,
                kind: settings.kind,
                settings: settings,
                session: &state
            )
            guard !transformedStroke.points.isEmpty else { return }
            emit(transformedStroke)
        }
    }

    private static func makeLineGeneratorVariantStroke(
        from stroke: StrokeDescriptor,
        kind: GeneratorKind,
        settings: GeneratorSettings,
        session: inout GeneratorStrokeSessionState
    ) -> StrokeDescriptor {
        guard let first = stroke.points.first else { return stroke }

        var random = session.random
        var previousBase = session.lastBasePoint ?? first
        var previousOutput = session.lastOutputPoint ?? first
        var phase = session.fractureImpulse
        var angularState = session.angularVelocity
        let brushSize = Double(max(stroke.brush.size, 1))
        var output: [StrokePoint] = []
        output.reserveCapacity(stroke.points.count)

        for point in stroke.points {
            let dx = point.x - previousBase.x
            let dy = point.y - previousBase.y
            let distance = hypot(dx, dy)
            guard distance > 0.0001 else {
                output.append(previousOutput)
                previousBase = point
                continue
            }
            let angle = atan2(dy, dx)
            let normalX = -sin(angle)
            let normalY = cos(angle)
            let resolved: StrokePoint

            switch kind {
            case .elasticWhip:
                let response = 0.16 + Double(settings.density) * 0.34
                phase += distance / max(brushSize * (1.2 + Double(settings.branch) * 2.8), 1)
                angularState = (angularState * 0.82) + (angle - angularState) * 0.18
                let wave = sin(phase) * brushSize * (0.2 + Double(settings.drift) * 2.1)
                resolved = StrokePoint(
                    x: previousOutput.x + (point.x - previousOutput.x) * response + normalX * wave,
                    y: previousOutput.y + (point.y - previousOutput.y) * response + normalY * wave,
                    pressure: point.pressure
                )
            case .tremorTrace:
                phase += distance / max(brushSize * 0.22, 0.8)
                let amplitude = brushSize * (0.08 + Double(settings.drift) * 0.82)
                let tremor = (sin(phase * 2.7) * 0.68 + sin(phase * 5.3) * 0.23)
                    * amplitude
                    + random.double(in: -0.18...0.18) * amplitude
                resolved = StrokePoint(
                    x: point.x + normalX * tremor,
                    y: point.y + normalY * tremor,
                    pressure: point.pressure
                )
            case .angularBreaks:
                let turnProbability = 0.04 + Double(settings.branch) * 0.22
                if random.double(in: 0...1) < turnProbability {
                    angularState += random.double(in: -1...1) * (.pi / 2)
                } else {
                    let snap = .pi / (3 + Double(Int(settings.density * 3)))
                    angularState = (angle / snap).rounded() * snap
                }
                resolved = StrokePoint(
                    x: previousOutput.x + cos(angularState) * distance,
                    y: previousOutput.y + sin(angularState) * distance,
                    pressure: point.pressure
                )
            case .automaticLines, .driftDraw:
                resolved = point
            }

            output.append(resolved)
            previousBase = point
            previousOutput = resolved
        }

        session.random = random
        session.lastBasePoint = previousBase
        session.lastOutputPoint = previousOutput
        session.fractureImpulse = phase
        session.angularVelocity = angularState

        var result = stroke
        result.points = kind == .angularBreaks ? output : smoothStrokePoints(output)
        return result
    }

    private static func makeDriftDrawStroke(
        from stroke: StrokeDescriptor,
        settings: GeneratorSettings,
        session: inout GeneratorStrokeSessionState
    ) -> StrokeDescriptor {
        guard !stroke.points.isEmpty else { return stroke }

        var random = session.random
        var previous = session.lastBasePoint ?? stroke.points[0]
        var driftOffset = session.driftOffset
        var driftVelocity = session.angularVelocity
        var phase = session.fractureImpulse
        let brushSize = Double(max(stroke.brush.size, 1))
        let amplitude = brushSize * (0.16 + Double(settings.drift) * 2.8)
        let response = 0.08 + Double(settings.density) * 0.18

        let points = stroke.points.map { point -> StrokePoint in
            let dx = point.x - previous.x
            let dy = point.y - previous.y
            let distance = max(hypot(dx, dy), 0.0001)
            let normalX = -dy / distance
            let normalY = dx / distance
            phase += distance / max(brushSize * (2.5 - Double(settings.branch)), 1)
            driftVelocity += random.double(in: -1...1) * response
            driftVelocity *= 0.84
            driftOffset = (driftOffset * 0.88) + driftVelocity * amplitude
            let wave = sin(phase) * amplitude * (0.35 + Double(settings.branch) * 0.8)
            previous = point
            return StrokePoint(
                x: point.x + normalX * (driftOffset + wave),
                y: point.y + normalY * (driftOffset + wave),
                pressure: point.pressure
            )
        }

        session.random = random
        session.lastBasePoint = previous
        session.lastOutputPoint = points.last
        session.driftOffset = driftOffset
        session.angularVelocity = driftVelocity
        session.fractureImpulse = phase

        var result = stroke
        result.points = smoothStrokePoints(points)
        return result
    }

    private static func makeAutomaticLineStroke(
        from stroke: StrokeDescriptor,
        settings: GeneratorSettings,
        session: inout GeneratorStrokeSessionState
    ) -> StrokeDescriptor {
        guard !stroke.points.isEmpty else {
            return stroke
        }

        var random = session.random
        var lastBasePoint = session.lastBasePoint ?? stroke.points.first
        var lastOutputPoint = session.lastOutputPoint ?? stroke.points.first
        var driftOffset = session.driftOffset
        var angularVelocity = session.angularVelocity
        var fractureImpulse = session.fractureImpulse
        var fractureCountdown = session.fractureCountdown
        let brushSize = Double(max(stroke.brush.size, 1))
        let driftPower = pow(Double(settings.drift), 2.15)
        let densityPower = pow(Double(settings.density), 1.7)
        let branchPower = pow(Double(settings.branch), 1.85)
        let driftDistance = brushSize * (0.18 + (driftPower * 18.0))
        let lagDistance = brushSize * (0.04 + (driftPower * 6.4))
        let densityGain = 0.06 + (densityPower * 2.2)
        var curlPhase = random.double(in: 0...(Double.pi * 2))
        var curlVelocity = random.double(in: -0.35...0.35) * (0.18 + driftPower * 1.6)

        let transformedPoints = stroke.points.map { point -> StrokePoint in
            let base = CanvasPoint(x: point.x, y: point.y)
            let previousBase = CanvasPoint(x: lastBasePoint?.x ?? point.x, y: lastBasePoint?.y ?? point.y)
            let dx = base.x - previousBase.x
            let dy = base.y - previousBase.y
            let distance = max(sqrt((dx * dx) + (dy * dy)), 0.0001)
            let tangent = CanvasPoint(x: dx / distance, y: dy / distance)
            let normal = CanvasPoint(x: -tangent.y, y: tangent.x)

            angularVelocity += random.double(in: -1.85...1.85) * (0.18 + driftPower * 3.4)
            angularVelocity *= max(0.18, 0.62 - (driftPower * 0.34))

            if fractureCountdown <= 0,
               random.double(in: 0...1) < (0.04 + driftPower * 0.3 + branchPower * 0.22) {
                fractureImpulse = random.double(in: -1...1) * driftDistance * (1.2 + driftPower * 3.6)
                fractureCountdown = Int(random.double(in: 2...8))
            } else if fractureCountdown > 0 {
                fractureCountdown -= 1
                fractureImpulse *= 0.72
            } else {
                fractureImpulse *= 0.45
            }

            driftOffset =
                (driftOffset * max(0.08, 0.48 - densityGain * 0.16)) +
                (angularVelocity * driftDistance) +
                random.double(in: -1.8...1.8) * driftDistance * (0.22 + densityGain) +
                fractureImpulse

            curlVelocity += random.double(in: -0.28...0.28) * (0.14 + driftPower * 0.9 + branchPower * 0.45)
            curlVelocity *= 0.92
            curlPhase += curlVelocity

            let lagged = CanvasPoint(
                x: base.x - (tangent.x * lagDistance),
                y: base.y - (tangent.y * lagDistance)
            )
            let rebound = sin(Double(point.pressure) * .pi + angularVelocity * 0.5) * driftDistance * (0.12 + branchPower * 0.55)
            let forwardWhip = tangent.x * fractureImpulse * (0.12 + driftPower * 0.28)
            let forwardWhipY = tangent.y * fractureImpulse * (0.12 + driftPower * 0.28)
            let curlRadius = driftDistance * (0.08 + driftPower * 0.42 + branchPower * 0.16)
            let curlX = cos(curlPhase) * curlRadius
            let curlY = sin(curlPhase) * curlRadius
            let output = CanvasPoint(
                x: lagged.x + (normal.x * (driftOffset + rebound + curlY)) + forwardWhip + (tangent.x * curlX),
                y: lagged.y + (normal.y * (driftOffset + rebound + curlY)) + forwardWhipY + (tangent.y * curlX)
            )

            lastBasePoint = point
            lastOutputPoint = StrokePoint(x: output.x, y: output.y, pressure: point.pressure)
            return StrokePoint(x: output.x, y: output.y, pressure: point.pressure)
        }

        session.random = random
        session.lastBasePoint = lastBasePoint
        session.lastOutputPoint = lastOutputPoint
        session.driftOffset = driftOffset
        session.angularVelocity = angularVelocity
        session.fractureImpulse = fractureImpulse
        session.fractureCountdown = fractureCountdown

        return StrokeDescriptor(
            tool: stroke.tool,
            color: stroke.color,
            brush: stroke.brush,
            points: smoothStrokePoints(transformedPoints),
            selectionShape: stroke.selectionShape,
            alphaLockEnabled: stroke.alphaLockEnabled,
            skipLeadingStamp: stroke.skipLeadingStamp,
            paintVariationSeed: stroke.paintVariationSeed,
            pigmentPalette: stroke.pigmentPalette,
            brushStreamID: stroke.brushStreamID
        )
    }

    private static func makeAutomaticLineBranchStroke(
        from stroke: StrokeDescriptor,
        settings: GeneratorSettings,
        session: inout GeneratorStrokeSessionState
    ) -> StrokeDescriptor? {
        guard stroke.points.count >= 4 else {
            return nil
        }

        var random = session.random
        let branchPower = pow(Double(settings.branch), 1.75)
        let driftPower = pow(Double(settings.drift), 1.5)
        let probability = min(0.96, 0.08 + (branchPower * 1.05))
        guard random.double(in: 0...1) < probability else {
            session.random = random
            return nil
        }

        let branchStartIndex = min(max(Int(Double(stroke.points.count - 2) * random.double(in: 0.3...0.75)), 1), stroke.points.count - 2)
        let branchBase = stroke.points[branchStartIndex]
        let nextPoint = stroke.points[branchStartIndex + 1]
        let dx = nextPoint.x - branchBase.x
        let dy = nextPoint.y - branchBase.y
        let distance = max(sqrt((dx * dx) + (dy * dy)), 0.0001)
        let tangent = CanvasPoint(x: dx / distance, y: dy / distance)
        let angle = random.double(in: 0.9...2.4) * (random.double(in: 0...1) > 0.5 ? 1 : -1)
        let rotated = CanvasPoint(
            x: (tangent.x * cos(angle)) - (tangent.y * sin(angle)),
            y: (tangent.x * sin(angle)) + (tangent.y * cos(angle))
        )

        let branchPointCount = max(6, Int(Double(stroke.points.count) * random.double(in: 0.6...1.25)))
        let step = Double(max(stroke.brush.size, 1)) * random.double(in: 1.8...3.8)
        var points: [StrokePoint] = [branchBase]
        var current = CanvasPoint(x: branchBase.x, y: branchBase.y)
        for index in 0..<branchPointCount {
            let drift = random.double(in: -2.4...2.4) * (0.15 + driftPower * 1.8) * Double(max(stroke.brush.size, 1))
            let curl = sin(Double(index) * random.double(in: 0.45...1.1)) * Double(max(stroke.brush.size, 1)) * (0.12 + branchPower * 0.95)
            current = CanvasPoint(
                x: current.x + (rotated.x * step) - (rotated.y * drift * 0.55) + (tangent.x * curl),
                y: current.y + (rotated.y * step) + (rotated.x * drift * 0.55) + (tangent.y * curl)
            )
            let taperedPressure = max(0.18, branchBase.pressure * Float(1 - (Double(index + 1) / Double(branchPointCount + 1)) * 0.55))
            points.append(StrokePoint(x: current.x, y: current.y, pressure: taperedPressure))
        }

        session.random = random
        return StrokeDescriptor(
            tool: stroke.tool,
            color: stroke.color.withAlpha(stroke.color.alpha * Float(0.58 + (settings.branch * 0.18))),
            brush: stroke.brush,
            points: smoothStrokePoints(points),
            selectionShape: stroke.selectionShape,
            alphaLockEnabled: stroke.alphaLockEnabled,
            paintVariationSeed: derivedPaintVariationSeed(stroke.paintVariationSeed, salt: 0xB12A_4C4D),
            pigmentPalette: stroke.pigmentPalette
        )
    }

    private static func makeAutomaticLineCompanionStrokes(
        from stroke: StrokeDescriptor,
        settings: GeneratorSettings,
        session: inout GeneratorStrokeSessionState
    ) -> [StrokeDescriptor] {
        guard stroke.points.count >= 3 else {
            return []
        }

        var random = session.random
        let densityPower = pow(Double(settings.density), 1.8)
        let driftPower = pow(Double(settings.drift), 1.5)
        let branchPower = pow(Double(settings.branch), 1.5)
        let extraStrokeCount = min(5, Int((densityPower * 5.6).rounded(.down)))
        guard extraStrokeCount > 0 else {
            session.random = random
            return []
        }

        let brushSize = Double(max(stroke.brush.size, 1))
        let output: [StrokeDescriptor] = (0..<extraStrokeCount).map { index in
            let lateralSign = index.isMultiple(of: 2) ? 1.0 : -1.0
            let fanAngle = random.double(in: 0.45...1.85) * lateralSign
            // 伴随线仍应围绕手势活动；原上限可偏离十几个笔宽，
            // 会令单步历史脏区膨胀并提前触发内存淘汰。
            let lateralOffset = brushSize * random.double(in: 1.2...4.5) * (0.16 + driftPower * 0.72) * lateralSign
            let forwardLag = brushSize * random.double(in: 0.8...3.4) * (0.12 + driftPower * 0.9)
            let points: [StrokePoint] = stroke.points.enumerated().map { pointIndex, point in
                let previous = pointIndex > 0 ? stroke.points[pointIndex - 1] : point
                let dx = point.x - previous.x
                let dy = point.y - previous.y
                let distance = max(sqrt((dx * dx) + (dy * dy)), 0.0001)
                let tangent = CanvasPoint(x: dx / distance, y: dy / distance)
                let normal = CanvasPoint(x: -tangent.y, y: tangent.x)
                let rotated = CanvasPoint(
                    x: (normal.x * cos(fanAngle)) - (normal.y * sin(fanAngle)),
                    y: (normal.x * sin(fanAngle)) + (normal.y * cos(fanAngle))
                )
                let noise = random.double(in: -2.8...2.8) * brushSize * (0.05 + branchPower * 0.8)
                let hook = sin(Double(pointIndex) * random.double(in: 0.35...0.9)) * brushSize * (0.1 + branchPower * 1.1)
                return StrokePoint(
                    x: point.x + (rotated.x * (lateralOffset + noise)) - (tangent.x * (forwardLag - hook)),
                    y: point.y + (rotated.y * (lateralOffset + noise)) - (tangent.y * (forwardLag - hook)),
                    pressure: max(0.12, point.pressure * Float(0.55 + random.double(in: 0.05...0.18)))
                )
            }

            return StrokeDescriptor(
                tool: stroke.tool,
                color: stroke.color.withAlpha(stroke.color.alpha * Float(0.28 + random.double(in: 0.08...0.18))),
                brush: stroke.brush,
                points: smoothStrokePoints(points),
                selectionShape: stroke.selectionShape,
                alphaLockEnabled: stroke.alphaLockEnabled,
                paintVariationSeed: derivedPaintVariationSeed(
                    stroke.paintVariationSeed,
                    salt: UInt32(index + 1) &* 0x45D9_F3B
                ),
                pigmentPalette: stroke.pigmentPalette
            )
        }

        session.random = random
        return output
    }

    private static func smoothStrokePoints(_ points: [StrokePoint]) -> [StrokePoint] {
        guard points.count >= 3 else { return points }

        var output: [StrokePoint] = [points[0]]
        for index in 0..<(points.count - 1) {
            let p0 = index > 0 ? points[index - 1] : points[index]
            let p1 = points[index]
            let p2 = points[index + 1]
            let p3 = (index + 2) < points.count ? points[index + 2] : p2
            let distance = max(hypot(p2.x - p1.x, p2.y - p1.y), 0.0001)
            let subdivisions = max(Int(distance / 1.8), 4)

            for step in 1...subdivisions {
                let t = Double(step) / Double(subdivisions)
                let t2 = t * t
                let t3 = t2 * t
                let x = 0.5 * (
                    (2 * p1.x) +
                    (-p0.x + p2.x) * t +
                    ((2 * p0.x) - (5 * p1.x) + (4 * p2.x) - p3.x) * t2 +
                    (-p0.x + (3 * p1.x) - (3 * p2.x) + p3.x) * t3
                )
                let y = 0.5 * (
                    (2 * p1.y) +
                    (-p0.y + p2.y) * t +
                    ((2 * p0.y) - (5 * p1.y) + (4 * p2.y) - p3.y) * t2 +
                    (-p0.y + (3 * p1.y) - (3 * p2.y) + p3.y) * t3
                )
                let pressure = Float(
                    0.5 * (
                        (2 * Double(p1.pressure)) +
                        (-Double(p0.pressure) + Double(p2.pressure)) * t +
                        ((2 * Double(p0.pressure)) - (5 * Double(p1.pressure)) + (4 * Double(p2.pressure)) - Double(p3.pressure)) * t2 +
                        (-Double(p0.pressure) + (3 * Double(p1.pressure)) - (3 * Double(p2.pressure)) + Double(p3.pressure)) * t3
                    )
                )
                output.append(
                    StrokePoint(
                        x: x,
                        y: y,
                        pressure: min(max(pressure, 0.05), 1)
                    )
                )
            }
        }
        return output
    }

    private static func derivedPaintVariationSeed(_ seed: UInt32, salt: UInt32) -> UInt32 {
        var value = seed ^ (salt &* 0x9E37_79B9)
        value ^= value >> 16
        value &*= 0x7FEB_352D
        value ^= value >> 15
        value &*= 0x846C_A68B
        value ^= value >> 16
        return value == 0 ? (salt | 1) : value
    }

}

private struct GeneratorStrokeSessionState {
    var lastBasePoint: StrokePoint?
    var lastOutputPoint: StrokePoint?
    var driftOffset: Double = 0
    var angularVelocity: Double = 0
    var fractureImpulse: Double = 0
    var fractureCountdown: Int = 0
    var random: GeneratorRandom

    init(kind: GeneratorKind = .automaticLines) {
        random = GeneratorRandom(seed: Self.seed(for: kind))
    }

    private static func seed(for kind: GeneratorKind) -> UInt64 {
        kind.rawValue.utf8.reduce(0xA076_1D64_78BD_642F) { partial, byte in
            (partial ^ UInt64(byte)) &* 0xE703_7ED1_A0B4_28DB
        }
    }
}

private struct GeneratorRandom {
    private var state: UInt64

    init(seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        state = seed
    }

    mutating func float(in range: ClosedRange<Float>) -> Float {
        let unit = Float(nextUnit())
        return range.lowerBound + ((range.upperBound - range.lowerBound) * unit)
    }

    mutating func double(in range: ClosedRange<Double>) -> Double {
        let unit = nextUnit()
        return range.lowerBound + ((range.upperBound - range.lowerBound) * unit)
    }

    private mutating func nextUnit() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let mantissa = state >> 11
        return Double(mantissa) / Double(1 << 53)
    }
}
