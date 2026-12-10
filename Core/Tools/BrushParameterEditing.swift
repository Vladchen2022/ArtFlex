import Foundation

@MainActor
protocol BrushParameterEditing {
    var brushToolSession: ToolSessionState { get }
    func editBrushParameters(resetPreview: Bool, _ change: (inout ToolSessionState) -> Void)
}

extension BrushParameterEditing {
    private func editBrushParameters(_ change: (inout ToolSessionState) -> Void) {
        editBrushParameters(resetPreview: false, change)
    }

    func setBrushSize(_ size: Float) {
        editBrushParameters { session in
            session.brush.size = max(1, size)
        }
    }

    func adjustBrushSize(by delta: Float) {
        let currentSize = brushToolSession.brush.size
        let direction: Float = delta == 0 ? 0 : (delta > 0 ? 1 : -1)
        let step = BrushSizeShortcut.step(for: currentSize)
        setBrushSize(currentSize + (direction * step))
    }

    func setBrushOpacity(_ opacity: Float) {
        editBrushParameters { session in
            session.brush.opacity = min(max(0, opacity), 1)
        }
    }

    func setBrushBuildMode(_ mode: BrushBuildMode) {
        editBrushParameters { session in
            session.brush.buildMode = mode
        }
    }

    func setBrushSpacingPercent(_ percent: Float) {
        editBrushParameters { session in
            session.brush.quickSpacingPercent = min(max(percent, 1), 1_000)
        }
    }

    func setBrushScatterAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.scatterAmount = min(max(amount, 0), 5)
        }
    }

    func setBrushJitterAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.jitterAmount = min(max(amount, 0), 1)
        }
    }

    func setBrushSizeJitterAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.quickSizeJitterAmount = min(max(amount, 0), 1)
        }
    }

    func setBrushAngleJitterAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.angleJitterAmount = min(max(amount, 0), 1)
        }
    }

    func setBrushColorJitterAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.colorJitterAmount = min(max(amount, 0), 1)
        }
    }

    func setPaintJitterAmount(_ amount: Float) {
        editBrushParameters { session in
            let clamped = min(max(amount, 0), 1)
            if session.brush.compoundBrush.enabled {
                session.brush.compoundBrush.globalPaintJitterAmount = clamped
            } else {
                session.brush.paintJitterAmount = clamped
            }
            if clamped <= 0.001 {
                session.brush.oilPaint.isEnabled = false
            }
        }
    }

    func setOilPaintEnabled(_ enabled: Bool) {
        editBrushParameters { session in
            session.brush.oilPaint.isEnabled = enabled && session.brush.effectivePaintJitterAmount > 0.001
        }
    }

    func setOilPaintNewColorLoad(_ amount: Float) {
        editBrushParameters { session in
            session.brush.oilPaint.newColorLoad = min(max(amount, 0), 1)
        }
    }

    func setOilPaintLightnessFollow(_ amount: Float) {
        editBrushParameters { session in
            session.brush.oilPaint.lightnessFollow = min(max(amount, 0), 1)
        }
    }

    func setOilPaintOutputMode(_ mode: OilPaintOutputMode) {
        editBrushParameters { session in
            session.oilPaintOutputMode = mode
        }
    }

    func setOilPaintPigmentBoundary(after componentIndex: Int, cumulativeWeight: Float) {
        editBrushParameters { session in
            session.oilPaintReservoir.setBoundary(
                after: componentIndex,
                cumulativeWeight: cumulativeWeight
            )
        }
    }

    var oilPaintPigmentPreviewComponents: [BrushPigmentComponent] {
        brushToolSession.oilPaintReservoir.palette(
            lightnessFollow: brushToolSession.brush.oilPaint.lightnessFollow
        ).components
    }

    func setPaintContrastAmount(_ amount: Float) {
        editBrushParameters { session in
            let clamped = min(max(amount, 0), 1)
            if session.brush.compoundBrush.enabled {
                session.brush.compoundBrush.globalPaintContrastAmount = clamped
            } else {
                session.brush.paintContrastAmount = clamped
            }
        }
    }

    func setBrushStampRotationDegrees(_ angleDegrees: Float) {
        editBrushParameters { session in
            var normalized = angleDegrees.truncatingRemainder(dividingBy: 360)
            if normalized < 0 {
                normalized += 360
            }
            session.brush.stampRotationDegrees = normalized
        }
    }

    func setBrushFollowsStrokeDirection(_ follows: Bool) {
        editBrushParameters { session in
            session.brush.followsStrokeDirection = follows
        }
    }

    func setPressureSensitivity(_ amount: Float) {
        editBrushParameters { session in
            session.brush.pressureSensitivity = min(max(amount, 0), 2)
        }
    }

    func setSizeLowerBound(_ amount: Float) {
        editBrushParameters { session in
            session.brush.sizeLowerBound = min(max(amount, 0), 1)
        }
    }

    func setPressureSizeAmount(_ amount: Float) {
        editBrushParameters { session in
            let clamped = min(max(amount, 0), 1)
            if session.brush.compoundBrush.enabled {
                session.brush.compoundBrush.globalPressureSizeAmount = clamped
            } else {
                session.brush.pressureSizeAmount = clamped
            }
        }
    }

    func setPressureOpacityAmount(_ amount: Float) {
        editBrushParameters { session in
            let clamped = min(max(amount, 0), 1)
            if session.brush.compoundBrush.enabled {
                session.brush.compoundBrush.globalPressureOpacityAmount = clamped
            } else {
                session.brush.pressureOpacityAmount = clamped
            }
        }
    }

    func setBuildUpOpacityCompensationAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.buildUpOpacityCompensationAmount = min(max(amount, 0), 1)
        }
    }

    func setCompoundPrimaryPressureSizeAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.pressureSizeAmount = min(max(amount, 0), 1)
        }
    }

    func setCompoundPrimaryPressureOpacityAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.pressureOpacityAmount = min(max(amount, 0), 1)
        }
    }

    var displayedPressureSizeAmount: Float {
        let brush = brushToolSession.brush
        return brush.compoundBrush.enabled
            ? brush.compoundBrush.globalPressureSizeAmount
            : brush.pressureSizeAmount
    }

    var displayedPressureOpacityAmount: Float {
        let brush = brushToolSession.brush
        return brush.compoundBrush.enabled
            ? brush.compoundBrush.globalPressureOpacityAmount
            : brush.pressureOpacityAmount
    }

    var displayedBuildUpOpacityCompensationAmount: Float {
        brushToolSession.brush.buildUpOpacityCompensationAmount
    }

    var displayedPaintJitterAmount: Float {
        brushToolSession.brush.effectivePaintJitterAmount
    }

    var displayedPaintContrastAmount: Float {
        brushToolSession.brush.effectivePaintContrastAmount
    }

    var sizePressureCurveState: CurveChannelState {
        brushToolSession.brush.resolvedSizePressureCurveState
    }

    var opacityPressureCurveState: CurveChannelState {
        brushToolSession.brush.resolvedOpacityPressureCurveState
    }

    func setSizePressureCurveState(_ state: CurveChannelState) {
        editBrushParameters { session in
            session.brush.setSizePressureCurveState(state)
        }
    }

    func setOpacityPressureCurveState(_ state: CurveChannelState) {
        editBrushParameters { session in
            session.brush.setOpacityPressureCurveState(state)
        }
    }

    func setSizeCurveValues(low: Float, mid: Float, high: Float) {
        editBrushParameters { session in
            session.brush.setLegacySizeCurveValues(low: low, mid: mid, high: high)
        }
    }

    func setSizeCurveLow(_ value: Float) {
        let brush = brushToolSession.brush
        setSizeCurveValues(low: value, mid: brush.sizeCurveMid, high: brush.sizeCurveHigh)
    }

    func setSizeCurveMid(_ value: Float) {
        let brush = brushToolSession.brush
        setSizeCurveValues(low: brush.sizeCurveLow, mid: value, high: brush.sizeCurveHigh)
    }

    func setSizeCurveHigh(_ value: Float) {
        let brush = brushToolSession.brush
        setSizeCurveValues(low: brush.sizeCurveLow, mid: brush.sizeCurveMid, high: value)
    }

    func setOpacityCurveValues(low: Float, mid: Float, high: Float) {
        editBrushParameters { session in
            session.brush.setLegacyOpacityCurveValues(low: low, mid: mid, high: high)
        }
    }

    func setOpacityCurveLow(_ value: Float) {
        let brush = brushToolSession.brush
        setOpacityCurveValues(low: value, mid: brush.opacityCurveMid, high: brush.opacityCurveHigh)
    }

    func setOpacityCurveMid(_ value: Float) {
        let brush = brushToolSession.brush
        setOpacityCurveValues(low: brush.opacityCurveLow, mid: value, high: brush.opacityCurveHigh)
    }

    func setOpacityCurveHigh(_ value: Float) {
        let brush = brushToolSession.brush
        setOpacityCurveValues(low: brush.opacityCurveLow, mid: brush.opacityCurveMid, high: value)
    }

    func applyOpacityCurvePreset(_ preset: PressureCurvePreset) {
        editBrushParameters { session in
            session.brush.setOpacityPressureCurveState(preset.opacityCurveState)
        }
    }

    func resetOpacityCurveToDefault() {
        let defaults = BrushSettings.stageOneDefault
        editBrushParameters { session in
            session.brush.setOpacityPressureCurveState(defaults.resolvedOpacityPressureCurveState)
        }
    }

    func applySizeCurvePreset(_ preset: PressureCurvePreset) {
        editBrushParameters { session in
            session.brush.setSizePressureCurveState(preset.sizeCurveState)
        }
    }

    func resetSizeCurveToDefault() {
        let defaults = BrushSettings.stageOneDefault
        editBrushParameters { session in
            session.brush.setSizePressureCurveState(defaults.resolvedSizePressureCurveState)
        }
    }

    func setCompoundBrushEnabled(_ enabled: Bool) {
        editBrushParameters { session in
            session.brush.setCompoundBrushEnabledUsingArtistDefault(enabled)
        }
    }

    func setCompoundBrushMode(_ mode: CompoundBrushMode) {
        editBrushParameters { session in
            session.brush.compoundBrush.mode = mode
        }
    }

    func restoreCompoundBrushEditingSnapshot(_ brush: BrushSettings) {
        editBrushParameters(resetPreview: true) { session in
            session.brush = brush
        }
    }

    func copyCompoundPrimaryTipToSecondary() {
        editBrushParameters(resetPreview: true) { session in
            session.brush.copyPrimaryTipToCompoundSecondary()
        }
    }

    func copyCompoundSecondaryTipToPrimary() {
        editBrushParameters(resetPreview: true) { session in
            session.brush.copyCompoundSecondaryTipToPrimary()
        }
    }

    func swapCompoundPrimaryAndSecondaryTips() {
        editBrushParameters(resetPreview: true) { session in
            session.brush.swapCompoundPrimaryAndSecondaryTips()
        }
    }

    func setCompoundSecondaryTipShape(_ tipShape: BrushTipShape) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.tipShape = tipShape
            if tipShape != .customRound {
                session.brush.compoundBrush.secondary.sourceSemantic = .procedural
                session.brush.compoundBrush.secondary.tipAssetID = nil
                session.brush.compoundBrush.secondary.importedSourceInfo = nil
                session.brush.compoundBrush.secondary.customTipMaskData = nil
            }
        }
    }

    func setCompoundSecondaryTipSoftness(_ softness: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.softness = min(max(softness, 0), 1)
        }
    }

    func setCompoundSecondaryTipRoundness(_ roundness: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.roundness = min(max(roundness, 0.25), 1)
        }
    }

    func setCompoundSecondaryTipAngleDegrees(_ angle: Float) {
        editBrushParameters { session in
            var normalized = angle.truncatingRemainder(dividingBy: 180)
            if normalized < 0 {
                normalized += 180
            }
            session.brush.compoundBrush.secondary.angleDegrees = normalized
        }
    }

    func setCompoundSecondaryFollowsStrokeDirection(_ value: Bool) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.followsStrokeDirection = value
        }
    }

    func updateCompoundSecondaryTipMask(_ data: Data?) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.tipShape = .customRound
            session.brush.compoundBrush.secondary.sourceSemantic = data == nil ? .procedural : .customMask
            session.brush.compoundBrush.secondary.tipAssetID = nil
            session.brush.compoundBrush.secondary.importedSourceInfo = nil
            session.brush.compoundBrush.secondary.customTipMaskData = data
        }
    }

    func clearCompoundSecondaryTipMask() {
        updateCompoundSecondaryTipMask(nil)
    }

    func setCompoundSecondarySize(_ size: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.size = min(max(size, 1), 512)
        }
    }

    func setCompoundSecondaryUsesRelativeSize(_ usesRelativeSize: Bool) {
        editBrushParameters { session in
            let primarySize = max(session.brush.size, 1)
            let resolvedCurrentSize = session.brush.compoundBrush.secondary.resolvedBaseSize(for: primarySize)
            session.brush.compoundBrush.secondary.sizeMode = usesRelativeSize ? .relativeToPrimary : .absolutePixels
            if usesRelativeSize {
                session.brush.compoundBrush.secondary.relativeSizeRatio = min(max(resolvedCurrentSize / primarySize, 0.05), 4.0)
            } else {
                session.brush.compoundBrush.secondary.size = min(max(resolvedCurrentSize, 1), 512)
            }
        }
    }

    func setCompoundSecondaryRelativeSizeRatio(_ ratio: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.relativeSizeRatio = min(max(ratio, 0.05), 4.0)
        }
    }

    func setCompoundSecondarySpacingPercent(_ percent: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.spacingPercent = min(max(percent, 1), 400)
        }
    }

    func setCompoundSecondaryPressureSizeAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.pressureSizeAmount = min(max(amount, 0), 1)
        }
    }

    func setCompoundSecondaryPressureOpacityAmount(_ amount: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.pressureOpacityAmount = min(max(amount, 0), 1)
        }
    }

    func setCompoundSecondaryTileRandomRotation(_ amount: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.tileRandomRotation = min(max(amount, 0), 1)
        }
    }

    func setCompoundSecondarySizeCurve(low: Float, mid: Float, high: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.sizeCurveLow = min(max(low, 0), 0.85)
            session.brush.compoundBrush.secondary.sizeCurveMid = min(max(mid, session.brush.compoundBrush.secondary.sizeCurveLow), 0.95)
            session.brush.compoundBrush.secondary.sizeCurveHigh = min(max(high, session.brush.compoundBrush.secondary.sizeCurveMid), 1)
        }
    }

    func setCompoundSecondaryOpacityCurve(low: Float, mid: Float, high: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.secondary.opacityCurveLow = min(max(low, 0), 0.85)
            session.brush.compoundBrush.secondary.opacityCurveMid = min(max(mid, session.brush.compoundBrush.secondary.opacityCurveLow), 0.95)
            session.brush.compoundBrush.secondary.opacityCurveHigh = min(max(high, session.brush.compoundBrush.secondary.opacityCurveMid), 1)
            session.brush.compoundBrush.secondary.opacityPressureCurve = nil
        }
    }

    func setCompoundPrimaryMixAtLowPressure(_ value: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.pressureMix.primaryAtLowPressure = min(max(value, 0), 1)
        }
    }

    func setCompoundPrimaryMixAtMidPressure(_ value: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.pressureMix.primaryAtMidPressure = min(max(value, 0), 1)
        }
    }

    func setCompoundPrimaryMixAtHighPressure(_ value: Float) {
        editBrushParameters { session in
            session.brush.compoundBrush.pressureMix.primaryAtHighPressure = min(max(value, 0), 1)
        }
    }

    func setCompoundPressureMix(_ settings: CompoundPressureMixSettings) {
        editBrushParameters { session in
            let low = min(max(settings.primaryAtLowPressure, 0), 1)
            let mid = min(max(settings.primaryAtMidPressure, 0), 1)
            let high = min(max(settings.primaryAtHighPressure, 0), 1)
            session.brush.compoundBrush.pressureMix = CompoundPressureMixSettings(
                primaryAtLowPressure: low,
                primaryAtMidPressure: mid,
                primaryAtHighPressure: high
            )
        }
    }

}
