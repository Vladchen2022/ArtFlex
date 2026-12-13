import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LongPressDraggableCell<Content: View>: NSViewRepresentable {
    let dragPayload: String
    let onActivate: () -> Void
    let onDragBegan: () -> Void
    let onDragEnded: () -> Void
    let content: Content

    init(
        dragPayload: String,
        onActivate: @escaping () -> Void,
        onDragBegan: @escaping () -> Void,
        onDragEnded: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.dragPayload = dragPayload
        self.onActivate = onActivate
        self.onDragBegan = onDragBegan
        self.onDragEnded = onDragEnded
        self.content = content()
    }

    private func themedContent(_ context: Context) -> AnyView {
        AnyView(content
            .environment(\.interfacePalette, context.environment.interfacePalette)
            .environment(\.colorScheme, context.environment.colorScheme))
    }

    func makeNSView(context: Context) -> LongPressDraggableCellNSView {
        let view = LongPressDraggableCellNSView()
        view.update(
            rootView: themedContent(context),
            dragPayload: dragPayload,
            onActivate: onActivate,
            onDragBegan: onDragBegan,
            onDragEnded: onDragEnded
        )
        return view
    }

    func updateNSView(_ nsView: LongPressDraggableCellNSView, context: Context) {
        nsView.update(
            rootView: themedContent(context),
            dragPayload: dragPayload,
            onActivate: onActivate,
            onDragBegan: onDragBegan,
            onDragEnded: onDragEnded
        )
    }
}

final class LongPressDraggableCellNSView: NSView, NSDraggingSource {
    private let longPressDuration: TimeInterval = 0.22
    private let dragThreshold: CGFloat = 3

    private let hostingView = NSHostingView(rootView: AnyView(EmptyView()))
    private var dragPayload = ""
    private var onActivate: (() -> Void)?
    private var onDragBegan: (() -> Void)?
    private var onDragEnded: (() -> Void)?

    private var pressWorkItem: DispatchWorkItem?
    private var mouseDownLocation: CGPoint?
    private var isMousePressed = false
    private var isLongPressArmed = false
    private var didStartDragging = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        rootView: AnyView,
        dragPayload: String,
        onActivate: @escaping () -> Void,
        onDragBegan: @escaping () -> Void,
        onDragEnded: @escaping () -> Void
    ) {
        hostingView.rootView = rootView
        self.dragPayload = dragPayload
        self.onActivate = onActivate
        self.onDragBegan = onDragBegan
        self.onDragEnded = onDragEnded
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        resetPressState(keepingMousePressed: true)
        isMousePressed = true
        mouseDownLocation = convert(event.locationInWindow, from: nil)

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isMousePressed, !self.didStartDragging else { return }
            self.isLongPressArmed = true
        }
        pressWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + longPressDuration, execute: workItem)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMousePressed, isLongPressArmed, !didStartDragging,
              let mouseDownLocation else {
            return
        }

        let location = convert(event.locationInWindow, from: nil)
        let dx = location.x - mouseDownLocation.x
        let dy = location.y - mouseDownLocation.y
        guard hypot(dx, dy) >= dragThreshold else { return }

        beginDragSession(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let shouldActivate = isMousePressed && !didStartDragging && !isLongPressArmed
        resetPressState()

        if shouldActivate {
            onActivate?()
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        resetPressState()
        onDragEnded?()
    }

    private func beginDragSession(with event: NSEvent) {
        guard !dragPayload.isEmpty else { return }

        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(dragPayload, forType: .string)
        pasteboardItem.setString(dragPayload, forType: NSPasteboard.PasteboardType(UTType.plainText.identifier))

        let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        draggingItem.setDraggingFrame(bounds, contents: dragPreviewImage())

        didStartDragging = true
        onDragBegan?()
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    private func dragPreviewImage() -> NSImage {
        let image = NSImage(size: bounds.size)
        guard let representation = bitmapImageRepForCachingDisplay(in: bounds) else {
            return image
        }

        cacheDisplay(in: bounds, to: representation)
        image.addRepresentation(representation)
        return image
    }

    private func resetPressState(keepingMousePressed: Bool = false) {
        pressWorkItem?.cancel()
        pressWorkItem = nil
        mouseDownLocation = nil
        isLongPressArmed = false
        didStartDragging = false
        if !keepingMousePressed {
            isMousePressed = false
        }
    }
}
