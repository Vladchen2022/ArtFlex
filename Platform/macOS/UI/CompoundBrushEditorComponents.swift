import AppKit
import SwiftUI

enum CompoundBrushPreviewChannel: String, CaseIterable, Identifiable {
    case result = "结果"
    case primary = "A 外形"
    case secondary = "B 纹理"

    var id: String { rawValue }
}

enum CompoundBrushPreviewBackground: String, CaseIterable, Identifiable {
    case dark = "深色"
    case light = "浅色"
    case checkerboard = "棋盘"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .dark: return "moon.fill"
        case .light: return "sun.max.fill"
        case .checkerboard: return "checkerboard.rectangle"
        }
    }
}

enum CompoundBrushPreviewPath: String, CaseIterable, Identifiable {
    case straight = "直线"
    case curve = "曲线"
    case pressureRamp = "压感"
    case scribble = "涂写"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .straight: return "line.diagonal"
        case .curve: return "scribble.variable"
        case .pressureRamp: return "arrow.right"
        case .scribble: return "pencil.and.scribble"
        }
    }

    func points(resolution: Int, pressure: Float) -> [StrokePoint] {
        let size = Double(resolution)
        let fixedPressure = min(max(pressure, 0.01), 1)
        switch self {
        case .straight:
            return (0...32).map { index in
                let t = Double(index) / 32
                return StrokePoint(x: size * (0.08 + (0.84 * t)), y: size * 0.5, pressure: fixedPressure)
            }
        case .curve:
            return (0...56).map { index in
                let t = Double(index) / 56
                return StrokePoint(
                    x: size * (0.07 + (0.86 * t)),
                    y: size * (0.5 + (sin(t * .pi * 2) * 0.23)),
                    pressure: fixedPressure
                )
            }
        case .pressureRamp:
            return (0...48).map { index in
                let t = Double(index) / 48
                return StrokePoint(
                    x: size * (0.07 + (0.86 * t)),
                    y: size * 0.5,
                    pressure: Float(0.06 + (0.94 * t))
                )
            }
        case .scribble:
            return (0...88).map { index in
                let t = Double(index) / 88
                let angle = t * .pi * 4
                return StrokePoint(
                    x: size * (0.5 + (cos(angle) * (0.35 - (0.12 * t)))),
                    y: size * (0.5 + (sin(angle * 1.5) * 0.28)),
                    pressure: fixedPressure
                )
            }
        }
    }
}

enum CompoundBrushDrawingPadCoordinateMapper {
    static func rasterPoint(
        forAppKitPoint point: CGPoint,
        in bounds: CGRect,
        resolution: Int
    ) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }

        let normalizedX = min(max((point.x - bounds.minX) / bounds.width, 0), 1)
        // AppKit views use a bottom-left origin, while the brush raster stores row zero at the top.
        let normalizedY = min(max((bounds.maxY - point.y) / bounds.height, 0), 1)
        let rasterExtent = CGFloat(max(resolution - 1, 0))
        return CGPoint(x: normalizedX * rasterExtent, y: normalizedY * rasterExtent)
    }
}

enum CompoundPressureMixCurveInteraction {
    static func nearestControlPoint(toX x: CGFloat, in plot: CGRect) -> Int {
        let candidates = [plot.minX, plot.midX, plot.maxX]
        return candidates.enumerated().min { lhs, rhs in
            abs(lhs.element - x) < abs(rhs.element - x)
        }?.offset ?? 1
    }

    static func secondaryStrength(atY y: CGFloat, in plot: CGRect) -> Float {
        Float(min(max((plot.maxY - y) / max(plot.height, 1), 0), 1))
    }
}

enum CompoundEditorSliderScale {
    case linear
    case logarithmic
}

struct CompoundEditorSlider: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let scale: CompoundEditorSliderScale
    let valueText: (Double) -> String
    let onPreview: (Double) -> Void
    let onCommit: (Double) -> Void
    let onEditingChanged: (Bool) -> Void

    @State private var draftValue: Double
    @State private var text: String
    @State private var isSliding = false
    @FocusState private var isTextFocused: Bool

    init(
        title: String,
        value: Double,
        range: ClosedRange<Double>,
        scale: CompoundEditorSliderScale = .linear,
        valueText: @escaping (Double) -> String,
        onPreview: @escaping (Double) -> Void = { _ in },
        onCommit: @escaping (Double) -> Void,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.title = title
        self.value = value
        self.range = range
        self.scale = scale
        self.valueText = valueText
        self.onPreview = onPreview
        self.onCommit = onCommit
        self.onEditingChanged = onEditingChanged
        _draftValue = State(initialValue: min(max(value, range.lowerBound), range.upperBound))
        _text = State(initialValue: valueText(value))
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.82))
                .frame(width: 92, alignment: .leading)

            Slider(
                value: Binding(
                    get: { sliderPosition(for: draftValue) },
                    set: { position in
                        let updated = resolvedValue(for: position)
                        draftValue = updated
                        onPreview(updated)
                    }
                ),
                in: sliderRange,
                onEditingChanged: { editing in
                    isSliding = editing
                    if editing {
                        onEditingChanged(true)
                    } else {
                        commit(draftValue)
                        onEditingChanged(false)
                    }
                }
            )
            .controlSize(.small)
            .onChange(of: draftValue) { _, updated in
                if isTextFocused == false {
                    text = valueText(updated)
                }
            }

            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.96))
                .multilineTextAlignment(.trailing)
                .frame(width: 68, height: 22)
                .padding(.horizontal, 5)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.black.opacity(isTextFocused ? 0.32 : 0.18))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(
                            isTextFocused ? Color.accentColor.opacity(0.75) : Color.white.opacity(0.08),
                            lineWidth: 1
                        )
                )
                .focused($isTextFocused)
                .onSubmit {
                    commitText()
                    isTextFocused = false
                }
                .onChange(of: isTextFocused) { wasFocused, isFocused in
                    if wasFocused == false, isFocused {
                        onEditingChanged(true)
                    }
                    if wasFocused, isFocused == false {
                        commitText()
                        onEditingChanged(false)
                    }
                }
        }
        .onChange(of: value) { _, updated in
            guard isSliding == false, isTextFocused == false else { return }
            draftValue = min(max(updated, range.lowerBound), range.upperBound)
            text = valueText(draftValue)
        }
    }

    private var sliderRange: ClosedRange<Double> {
        scale == .linear ? range : 0...1
    }

    private func resolvedValue(for position: Double) -> Double {
        switch scale {
        case .linear:
            return min(max(position, range.lowerBound), range.upperBound)
        case .logarithmic:
            let lower = max(range.lowerBound, 0.000_001)
            let upper = max(range.upperBound, lower)
            let exponent = min(max(position, 0), 1)
            return lower * pow(upper / lower, exponent)
        }
    }

    private func sliderPosition(for actualValue: Double) -> Double {
        let clamped = min(max(actualValue, range.lowerBound), range.upperBound)
        switch scale {
        case .linear:
            return clamped
        case .logarithmic:
            let lower = max(range.lowerBound, 0.000_001)
            let upper = max(range.upperBound, lower)
            guard upper > lower else { return 0 }
            return log(clamped / lower) / log(upper / lower)
        }
    }

    private func commitText() {
        guard let parsed = parsedValue(from: text) else {
            text = valueText(draftValue)
            return
        }
        let clamped = min(max(parsed, range.lowerBound), range.upperBound)
        draftValue = clamped
        commit(clamped)
    }

    private func commit(_ newValue: Double) {
        let clamped = min(max(newValue, range.lowerBound), range.upperBound)
        draftValue = clamped
        text = valueText(clamped)
        onCommit(clamped)
    }

    private func parsedValue(from source: String) -> Double? {
        let normalized = source.replacingOccurrences(of: ",", with: ".")
        guard let range = normalized.range(
            of: #"[-+]?(?:\d+(?:\.\d*)?|\.\d+)"#,
            options: .regularExpression
        ), let number = Double(normalized[range]) else {
            return nil
        }
        if valueText(value).contains("%"), self.range.upperBound <= 1.0001 {
            return number / 100
        }
        return number
    }
}
