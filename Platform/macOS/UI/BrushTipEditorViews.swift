import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BrushTipImportCandidate: Identifiable {
    let id = UUID()
    let image: NSImage
    let sourceLabel: String
}

struct BrushTipStrokePreview: View {
    @Environment(\.interfacePalette) private var palette
    let brush: BrushSettings
    let maskData: Data?

    private let samples: [(String, Float)] = [
        ("轻", 0.2),
        ("中", 0.5),
        ("重", 0.85)
    ]

    var body: some View {
        VStack(spacing: 5) {
            ForEach(Array(samples.enumerated()), id: \.offset) { index, sample in
                HStack(spacing: 6) {
                    Text(sample.0)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(palette.muted)
                        .frame(width: 14)

                    if let image = StageOneBrushPreviewRasterizer.compoundStrokePreviewImage(
                        for: brush,
                        resolution: 64,
                        width: 360,
                        pressure: sample.1,
                        paintVariationSeed: UInt32(index)
                    ) {
                        Image(decorative: image, scale: 1)
                            .renderingMode(.template)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .foregroundStyle(palette.text)
                    } else {
                        Text(maskData == nil ? "当前为程序化圆形笔尖" : "无法生成预览")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(palette.muted)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 43, maxHeight: 43)
                .padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(palette.field))
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.field)
    }
}

struct BrushTipImportSheet: View {
    let candidate: BrushTipImportCandidate
    @ObservedObject var viewModel: WorkspaceViewModel
    let onCancel: () -> Void
    let onApply: (BrushTipImageImportOptions) -> Void

    @State private var options = BrushTipImageImportOptions()

    private var previewMaskData: Data? {
        viewModel.brushTipImportPreviewMask(from: candidate.image, options: options)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("导入笔尖图片")
                        .font(.system(size: 17, weight: .bold))
                    Text("先确认取样方式；原图不会被修改")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(candidate.sourceLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 12) {
                importPreviewCard(title: "原图") {
                    Image(nsImage: candidate.image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                }
                importPreviewCard(title: "笔尖遮罩") {
                    if let previewMaskData,
                       let image = StageOneBrushPreviewRasterizer.editorMaskImage(
                           from: previewMaskData,
                           resolution: tipMaskResolution,
                           cropToContent: false
                       ) {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.none)
                            .scaledToFit()
                    } else {
                        Text("当前设置没有可用内容")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Picker("取样", selection: $options.interpretation) {
                    ForEach(BrushTipImageInterpretation.allCases, id: \.self) { interpretation in
                        Text(interpretation.displayName).tag(interpretation)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 18) {
                    Toggle("反相", isOn: $options.isInverted)
                    Toggle("自动裁切内容", isOn: $options.cropsToContent)
                    Toggle("阈值", isOn: $options.usesThreshold)
                }
                .toggleStyle(.checkbox)

                if options.usesThreshold {
                    HStack(spacing: 10) {
                        Text("阈值")
                            .font(.system(size: 11, weight: .semibold))
                        Slider(value: $options.threshold, in: 0.02...0.98)
                        Text("\(Int((options.threshold * 100).rounded()))%")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("载入为草稿") { onApply(options) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(previewMaskData == nil)
            }
        }
        .padding(18)
        .frame(width: 560)
        .interactiveDismissDisabled()
    }

    private func importPreviewCard<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.black.opacity(0.14))
                content()
                    .padding(8)
            }
            .frame(maxWidth: .infinity, minHeight: 190, maxHeight: 190)
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.primary.opacity(0.10)))
        }
        .frame(maxWidth: .infinity)
    }
}

enum TipPaintMode {
    case round
    case square
    case eraser

    var systemImage: String {
        switch self {
        case .round: "circle.fill"
        case .square: "square.fill"
        case .eraser: "eraser.fill"
        }
    }
}

struct TipMaskCanvasView: NSViewRepresentable {
    let maskData: Data?
    let syncToken: String
    let fitImportedPreview: Bool
    let paintMode: TipPaintMode
    let editorBrushSize: Float
    let onRequestPaintModeShortcut: (TipPaintMode) -> Void
    let onAdjustBrushSizeShortcut: (Float) -> Void
    let onFocusChanged: (Bool) -> Void
    let onImportImage: (NSImage) -> Void
    let onUndo: () -> Void
    let onRedo: () -> Void
    let onUpdateMask: (Data) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onRequestPaintModeShortcut: onRequestPaintModeShortcut,
            onAdjustBrushSizeShortcut: onAdjustBrushSizeShortcut,
            onFocusChanged: onFocusChanged,
            onImportImage: onImportImage,
            onUndo: onUndo,
            onRedo: onRedo,
            onUpdateMask: onUpdateMask
        )
    }

    func makeNSView(context: Context) -> TipMaskEditorNSView {
        let view = TipMaskEditorNSView()
        view.coordinator = context.coordinator
        view.update(
            maskData: maskData,
            syncToken: syncToken,
            fitImportedPreview: fitImportedPreview,
            paintMode: paintMode,
            editorBrushSize: editorBrushSize
        )
        return view
    }

    func updateNSView(_ nsView: TipMaskEditorNSView, context: Context) {
        nsView.coordinator = context.coordinator
        nsView.update(
            maskData: maskData,
            syncToken: syncToken,
            fitImportedPreview: fitImportedPreview,
            paintMode: paintMode,
            editorBrushSize: editorBrushSize
        )
    }

    final class Coordinator: NSObject {
        let onRequestPaintModeShortcut: (TipPaintMode) -> Void
        let onAdjustBrushSizeShortcut: (Float) -> Void
        let onFocusChanged: (Bool) -> Void
        let onImportImage: (NSImage) -> Void
        let onUndo: () -> Void
        let onRedo: () -> Void
        let onUpdateMask: (Data) -> Void

        init(
            onRequestPaintModeShortcut: @escaping (TipPaintMode) -> Void,
            onAdjustBrushSizeShortcut: @escaping (Float) -> Void,
            onFocusChanged: @escaping (Bool) -> Void,
            onImportImage: @escaping (NSImage) -> Void,
            onUndo: @escaping () -> Void,
            onRedo: @escaping () -> Void,
            onUpdateMask: @escaping (Data) -> Void
        ) {
            self.onRequestPaintModeShortcut = onRequestPaintModeShortcut
            self.onAdjustBrushSizeShortcut = onAdjustBrushSizeShortcut
            self.onFocusChanged = onFocusChanged
            self.onImportImage = onImportImage
            self.onUndo = onUndo
            self.onRedo = onRedo
            self.onUpdateMask = onUpdateMask
        }
    }
}

final class TipMaskEditorNSView: NSView, WorkspaceKeyboardFocusOwner {
    weak var coordinator: TipMaskCanvasView.Coordinator?

    private var maskBytes = [UInt8](repeating: 0, count: tipMaskResolution * tipMaskResolution)
    private var livePreviewRGBAData = Data(
        repeating: 255,
        count: tipMaskResolution * tipMaskResolution * 4
    )
    private var paintMode: TipPaintMode = .round
    private var editorBrushSize: Float = 28
    private var fitImportedPreview = false
    private var lastPaintPoint: CGPoint?
    private var hoverLocation: CGPoint?
    private var hasLocalChanges = false
    private var externalSyncToken = ""
    private var livePreviewImage: CGImage?
    private var livePreviewImageDirty = true
    private var accumulatedDirtyRect: CGRect = .null
    private var strokeBaseMaskBytes: [UInt8]?
    private var activeStrokePoints: [StrokePoint] = []
    private var activeStrokeRenderSession: StageOneBrushPreviewRasterizer.StrokeAlphaSession?
    private var shortcutContextArmed = false
    private var localKeyDownMonitor: Any?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 0
        layer?.masksToBounds = true
        registerForDraggedTypes([.fileURL, .tiff, .png])
        installLocalKeyDownMonitor()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        maskData: Data?,
        syncToken: String,
        fitImportedPreview: Bool,
        paintMode: TipPaintMode,
        editorBrushSize: Float
    ) {
        self.paintMode = paintMode
        let nextEditorBrushSize = min(max(editorBrushSize, 2), 128)
        if self.editorBrushSize != nextEditorBrushSize {
            self.editorBrushSize = nextEditorBrushSize
            needsDisplay = true
        }

        if syncToken != externalSyncToken {
            externalSyncToken = syncToken
            hasLocalChanges = false
            strokeBaseMaskBytes = nil
            activeStrokePoints = []
            activeStrokeRenderSession = nil
            self.fitImportedPreview = fitImportedPreview
            let nextMask = normalizedMaskData(maskData)
            if nextMask != maskBytes {
                maskBytes = nextMask
                rebuildLivePreviewRGBADataFromMask()
            }
            livePreviewImageDirty = true
            needsDisplay = true
            return
        }

        if !hasLocalChanges {
            if self.fitImportedPreview != fitImportedPreview {
                self.fitImportedPreview = fitImportedPreview
                livePreviewImageDirty = true
                needsDisplay = true
            }

            if maskData == nil, maskBytes.contains(where: { $0 != 0 }) {
                maskBytes = [UInt8](repeating: 0, count: tipMaskResolution * tipMaskResolution)
                rebuildLivePreviewRGBADataFromMask()
                livePreviewImageDirty = true
                needsDisplay = true
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        dirtyRect.fill()

        guard let context = NSGraphicsContext.current?.cgContext else { return }
        if let previewImage = resolvedPreviewImage() {
            let drawRect = previewDrawRect(for: previewImage)
            context.saveGState()
            context.interpolationQuality = .none
            context.translateBy(x: drawRect.minX, y: drawRect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(previewImage, in: CGRect(origin: .zero, size: drawRect.size))
            context.restoreGState()
        }

        if let hoverLocation {
            let diameter = indicatorDiameter(in: bounds.size)
            let circleRect = CGRect(
                x: hoverLocation.x - (diameter / 2),
                y: hoverLocation.y - (diameter / 2),
                width: diameter,
                height: diameter
            )
            context.setStrokeColor(NSColor.black.withAlphaComponent(0.28).cgColor)
            context.setLineWidth(1)
            context.strokeEllipse(in: circleRect)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        shortcutContextArmed = true
        coordinator?.onFocusChanged(true)
        let point = convert(event.locationInWindow, from: nil)
        let pressure = Float(event.pressure)
        hoverLocation = point
        lastPaintPoint = point
        hasLocalChanges = true
        fitImportedPreview = false
        livePreviewImageDirty = true
        accumulatedDirtyRect = .null
        strokeBaseMaskBytes = maskBytes
        activeStrokePoints = []
        let strokeBrush = strokeBrushSettings(for: paintMode)
        // Paint and erase both need positive coverage; mask subtraction happens during the merge.
        activeStrokeRenderSession = StageOneBrushPreviewRasterizer.makeStrokeAlphaSession(
            for: strokeBrush,
            resolution: tipMaskResolution
        )
        paintSegment(from: point, to: point, pressure: max(pressure, 0.1))
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let pressure = Float(event.pressure)
        hoverLocation = point
        paintSegment(from: lastPaintPoint ?? point, to: point, pressure: max(pressure, 0.1))
        lastPaintPoint = point
    }

    override func mouseUp(with event: NSEvent) {
        hoverLocation = convert(event.locationInWindow, from: nil)
        lastPaintPoint = nil
        if hasLocalChanges {
            if let update = activeStrokeRenderSession?.finish() {
                mergeRenderedStrokeAlphaUpdate(update)
                flushIncrementalDisplayIfNeeded()
            }
            livePreviewImageDirty = true
            needsDisplay = true
            coordinator?.onUpdateMask(Data(maskBytes))
            hasLocalChanges = false
        }
        strokeBaseMaskBytes = nil
        activeStrokePoints = []
        activeStrokeRenderSession = nil
        accumulatedDirtyRect = .null
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        hoverLocation = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        hoverLocation = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hoverLocation = nil
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
    }

    override func keyDown(with event: NSEvent) {
        if handleShortcutEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            shortcutContextArmed = true
            coordinator?.onFocusChanged(true)
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            shortcutContextArmed = false
            coordinator?.onFocusChanged(false)
        }
        return resigned
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        importableImage(from: sender.draggingPasteboard) == nil ? [] : .copy
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        importableImage(from: sender.draggingPasteboard) != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let image = importableImage(from: sender.draggingPasteboard) else { return false }
        coordinator?.onImportImage(image)
        return true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, let localKeyDownMonitor {
            NSEvent.removeMonitor(localKeyDownMonitor)
            self.localKeyDownMonitor = nil
        } else if newWindow != nil, localKeyDownMonitor == nil {
            installLocalKeyDownMonitor()
        }
    }

    private func installLocalKeyDownMonitor() {
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard self.isShortcutContextActive(for: event) else { return event }
            return self.handleShortcutEvent(event) ? nil : event
        }
    }

    private func isShortcutContextActive(for event: NSEvent) -> Bool {
        guard let window, NSApp.keyWindow === window else { return false }
        if let eventWindow = event.window, eventWindow !== window {
            return false
        }
        if window.firstResponder === self {
            return true
        }
        return shortcutContextArmed
    }

    private func handleShortcutEvent(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        if modifiers.contains(.command) || modifiers.contains(.control) {
            let shortcut = event.charactersIgnoringModifiers?.lowercased()
            if shortcut == "v" {
                return importImageFromPasteboard(NSPasteboard.general)
            }
            if shortcut == "z" {
                if event.modifierFlags.contains(.shift) {
                    coordinator?.onRedo()
                } else {
                    coordinator?.onUndo()
                }
                return true
            }
            return false
        }
        if let direction = brushSizeShortcutDirection(for: event) {
            coordinator?.onAdjustBrushSizeShortcut(direction)
            return true
        }
        guard modifiers.isEmpty,
              let shortcut = event.charactersIgnoringModifiers?.lowercased()
        else {
            return false
        }
        switch shortcut {
        case "e":
            coordinator?.onRequestPaintModeShortcut(.eraser)
            return true
        case "b":
            coordinator?.onRequestPaintModeShortcut(.round)
            return true
        case "s":
            coordinator?.onRequestPaintModeShortcut(.square)
            return true
        default:
            return false
        }
    }

    private func paintSegment(from start: CGPoint, to end: CGPoint, pressure: Float) {
        let editableRect = previewDrawRect(for: nil)
        guard editableRect.width > 0, editableRect.height > 0 else { return }

        let startMaskPoint = maskPoint(for: start, in: editableRect)
        let endMaskPoint = maskPoint(for: end, in: editableRect)
        let brush = strokeBrushSettings(for: paintMode)
        let startPoint = StrokePoint(x: Double(startMaskPoint.x), y: Double(startMaskPoint.y), pressure: pressure)
        let endPoint = StrokePoint(x: Double(endMaskPoint.x), y: Double(endMaskPoint.y), pressure: pressure)

        if activeStrokePoints.isEmpty {
            activeStrokePoints = [startPoint]
        }
        activeStrokePoints.append(endPoint)

        if let activeStrokeRenderSession {
            if let update = activeStrokeRenderSession.append(points: [startPoint, endPoint]) {
                mergeRenderedStrokeAlphaUpdate(update)
            }
            flushIncrementalDisplayIfNeeded()
            return
        }

        var scratchSamplingState: BrushStrokeSamplingState?
        guard let alphaBytes = StageOneBrushPreviewRasterizer.strokeAlphaBytes(
            for: brush,
            tool: .brush,
            resolution: tipMaskResolution,
            points: activeStrokePoints,
            samplingState: &scratchSamplingState,
            flushPendingSamples: true
        ) else {
            return
        }

        mergeRenderedStrokeAlphaBytes(
            alphaBytes,
            bounds: BrushPixelBounds(
                originX: 0,
                originY: 0,
                width: tipMaskResolution,
                height: tipMaskResolution
            ),
            paintMode: paintMode,
            buildMode: brush.buildMode
        )
        flushIncrementalDisplayIfNeeded()
    }

    private func currentRadius() -> Double {
        Double(editorBrushSize) * 0.5
    }

    private func flushIncrementalDisplayIfNeeded() {
        guard !accumulatedDirtyRect.isNull else { return }
        livePreviewImageDirty = true
        setNeedsDisplay(accumulatedDirtyRect.insetBy(dx: -2, dy: -2))
        accumulatedDirtyRect = .null
    }

    private func mergeRenderedStrokeAlphaBytes(
        _ alphaBytes: [UInt8],
        bounds: BrushPixelBounds,
        paintMode: TipPaintMode,
        buildMode: BrushBuildMode
    ) {
        guard
            bounds.originX >= 0,
            bounds.originY >= 0,
            bounds.originX + bounds.width <= tipMaskResolution,
            bounds.originY + bounds.height <= tipMaskResolution,
            alphaBytes.count == bounds.width * bounds.height
        else {
            return
        }

        var minX = tipMaskResolution
        var minY = tipMaskResolution
        var maxX = -1
        var maxY = -1

        for localY in 0..<bounds.height {
            for localX in 0..<bounds.width {
                let localIndex = (localY * bounds.width) + localX
                let alpha = alphaBytes[localIndex]

                let x = bounds.originX + localX
                let y = bounds.originY + localY
                let index = (y * tipMaskResolution) + x
                let existing = strokeBaseMaskBytes?[index] ?? maskBytes[index]
                let updated: UInt8
                switch paintMode {
                case .eraser:
                    updated = UInt8(max(0, Int(existing) - Int(alpha)))
                case .round, .square:
                    if buildMode == .buildUp {
                        updated = UInt8(min(255, Int(existing) + Int(alpha)))
                    } else {
                        updated = max(existing, alpha)
                    }
                }

                guard updated != maskBytes[index] else { continue }
                maskBytes[index] = updated

                minX = min(minX, x)
                minY = min(minY, y)
                maxX = max(maxX, x)
                maxY = max(maxY, y)
            }
        }

        guard maxX >= minX, maxY >= minY else { return }
        updateLivePreviewRGBAData(minX: minX, maxX: maxX, minY: minY, maxY: maxY)

        let editableRect = previewDrawRect(for: nil)
        let scaleX = editableRect.width / CGFloat(tipMaskResolution)
        let scaleY = editableRect.height / CGFloat(tipMaskResolution)
        let dirtyViewRect = CGRect(
            x: editableRect.minX + CGFloat(minX) * scaleX - 1,
            y: editableRect.minY + CGFloat(minY) * scaleY - 1,
            width: CGFloat(maxX - minX + 1) * scaleX + 2,
            height: CGFloat(maxY - minY + 1) * scaleY + 2
        )
        accumulatedDirtyRect = accumulatedDirtyRect.isNull ? dirtyViewRect : accumulatedDirtyRect.union(dirtyViewRect)
    }

    private func mergeRenderedStrokeAlphaUpdate(
        _ update: StageOneBrushPreviewRasterizer.StrokeAlphaUpdate
    ) {
        mergeRenderedStrokeAlphaBytes(
            update.alphaBytes,
            bounds: update.bounds,
            paintMode: paintMode,
            buildMode: .buildUp
        )
    }

    private func maskPoint(for viewPoint: CGPoint, in editableRect: CGRect) -> CGPoint {
        let normalizedX = min(max((viewPoint.x - editableRect.minX) / editableRect.width, 0), 1)
        let normalizedY = min(max((viewPoint.y - editableRect.minY) / editableRect.height, 0), 1)
        return CGPoint(
            x: normalizedX * CGFloat(tipMaskResolution - 1),
            y: normalizedY * CGFloat(tipMaskResolution - 1)
        )
    }

    private func indicatorDiameter(in size: CGSize) -> CGFloat {
        let editableRect = previewDrawRect(for: nil)
        return CGFloat(currentRadius() * 2) * (editableRect.width / CGFloat(tipMaskResolution))
    }

    private func normalizedMaskData(_ data: Data?) -> [UInt8] {
        guard let data = resampledMaskData(data, targetResolution: tipMaskResolution) else {
            return [UInt8](repeating: 0, count: tipMaskResolution * tipMaskResolution)
        }
        return [UInt8](data)
    }

    private func resolvedPreviewImage() -> CGImage? {
        if fitImportedPreview {
            return StageOneBrushPreviewRasterizer.editorMaskImage(
                from: Data(maskBytes),
                resolution: tipMaskResolution,
                cropToContent: true
            )
        }

        if livePreviewImageDirty || livePreviewImage == nil {
            livePreviewImage = makeLivePreviewImage()
            livePreviewImageDirty = false
        }
        return livePreviewImage
    }

    private func rebuildLivePreviewRGBADataFromMask() {
        updateLivePreviewRGBAData(
            minX: 0,
            maxX: tipMaskResolution - 1,
            minY: 0,
            maxY: tipMaskResolution - 1
        )
    }

    private func updateLivePreviewRGBAData(minX: Int, maxX: Int, minY: Int, maxY: Int) {
        guard minX <= maxX, minY <= maxY else { return }

        livePreviewRGBAData.withUnsafeMutableBytes { rawBytes in
            guard let destinationBaseAddress = rawBytes.bindMemory(to: UInt8.self).baseAddress else { return }

            for y in minY...maxY {
                let rowOffset = y * tipMaskResolution
                for x in minX...maxX {
                    let sourceIndex = rowOffset + x
                    let grayscale = 255 - maskBytes[sourceIndex]
                    let destinationIndex = sourceIndex * 4
                    destinationBaseAddress[destinationIndex] = grayscale
                    destinationBaseAddress[destinationIndex + 1] = grayscale
                    destinationBaseAddress[destinationIndex + 2] = grayscale
                    destinationBaseAddress[destinationIndex + 3] = 255
                }
            }
        }
    }

    private func makeLivePreviewImage() -> CGImage? {
        let bytesPerPixel = 4
        let bytesPerRow = tipMaskResolution * bytesPerPixel

        guard
            let provider = CGDataProvider(data: livePreviewRGBAData as CFData),
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else {
            return nil
        }

        return CGImage(
            width: tipMaskResolution,
            height: tipMaskResolution,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func strokeBrushSettings(for paintMode: TipPaintMode) -> BrushSettings {
        var brush = BrushSettings.stageOneDefault
        brush.size = editorBrushSize
        brush.opacity = 1
        brush.spacingPercent = 5
        brush.scatterAmount = 0
        brush.jitterAmount = 0
        brush.colorJitterAmount = 0
        brush.paintJitterAmount = 0
        brush.paintContrastAmount = 0
        brush.stampRotationDegrees = 0
        brush.followsStrokeDirection = false
        brush.pressureSizeAmount = 0
        brush.pressureOpacityAmount = 0
        brush.compoundBrush.enabled = false
        switch paintMode {
        case .square:
            brush.tipShape = .square
            brush.customTipSourceSemantic = .procedural
            brush.customTipAssetID = nil
            brush.customTipImportedSourceInfo = nil
            brush.customTipMaskData = nil
            brush.customTipEnvelopeMaskData = nil
        case .round, .eraser:
            brush.tipShape = .hardRound
        }
        return brush
    }

    private func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let fittedSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: bounds.midX - (fittedSize.width / 2),
            y: bounds.midY - (fittedSize.height / 2),
            width: fittedSize.width,
            height: fittedSize.height
        )
    }

    private func previewDrawRect(for image: CGImage?) -> CGRect {
        let imageRect = bounds.insetBy(dx: 10, dy: 10)
        let imageSize: CGSize
        if let image {
            imageSize = CGSize(width: image.width, height: image.height)
        } else {
            imageSize = CGSize(width: tipMaskResolution, height: tipMaskResolution)
        }
        return aspectFitRect(imageSize: imageSize, in: imageRect)
    }

    private func importImageFromPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        guard let image = importableImage(from: pasteboard) else {
            return false
        }
        coordinator?.onImportImage(image)
        return true
    }

    private func importableImage(from pasteboard: NSPasteboard) -> NSImage? {
        if let image = pasteboard.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage {
            return image
        }

        if let item = pasteboard.pasteboardItems?.first {
            for type in [NSPasteboard.PasteboardType.png, .tiff] {
                if let data = item.data(forType: type), let image = NSImage(data: data) {
                    return image
                }
            }

            if let data = item.data(forType: .fileURL),
               let url = URL(dataRepresentation: data, relativeTo: nil),
               let image = NSImage(contentsOf: url) {
                return image
            }
        }

        return nil
    }
}

func resampledMaskData(_ data: Data?, targetResolution: Int) -> Data? {
    guard let data else { return nil }
    let side = Int(Double(data.count).squareRoot())
    guard side > 0, side * side == data.count else { return nil }

    if side == targetResolution {
        return data
    }

    let source = [UInt8](data)
    var destination = [UInt8](repeating: 0, count: targetResolution * targetResolution)

    for y in 0..<targetResolution {
        let sourceY = min(Int((Double(y) / Double(targetResolution)) * Double(side)), side - 1)
        for x in 0..<targetResolution {
            let sourceX = min(Int((Double(x) / Double(targetResolution)) * Double(side)), side - 1)
            destination[(y * targetResolution) + x] = source[(sourceY * side) + sourceX]
        }
    }

    return Data(destination)
}
