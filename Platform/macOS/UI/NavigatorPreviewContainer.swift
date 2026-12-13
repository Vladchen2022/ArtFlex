import AppKit
import SwiftUI

struct NavigatorPreviewContainer: View {
    @ObservedObject var proxy: WorkspaceViewModel.NavigatorPreviewProxy
    let viewModel: WorkspaceViewModel
    let visibleCanvasPolygon: [CanvasPoint]?
    let canvasSize: CanvasSize

    var body: some View {
        NavigatorPreviewPanel(
            sceneSnapshot: proxy.sceneSnapshot,
            redrawRevision: proxy.redrawRevision,
            visibleCanvasPolygon: visibleCanvasPolygon,
            canvasSize: canvasSize,
            viewModel: viewModel
        )
    }
}

private struct NavigatorPreviewPanel: View {
    @Environment(\.interfacePalette) private var palette
    let sceneSnapshot: CanvasSceneSnapshot
    let redrawRevision: UInt64
    let visibleCanvasPolygon: [CanvasPoint]?
    let canvasSize: CanvasSize
    let viewModel: WorkspaceViewModel
    @State private var isDraggingViewport = false

    var body: some View {
        GeometryReader { proxy in
            let presentation = CanvasPresentationBuilder.makePresentation(
                canvasSize: canvasSize,
                viewport: .stageOneDefault,
                availableWidth: proxy.size.width,
                availableHeight: proxy.size.height,
                padding: 10
            )
            let documentCenter = CanvasPoint(
                x: presentation.documentOrigin.x + (presentation.documentDisplaySize.x / 2),
                y: presentation.documentOrigin.y + (presentation.documentDisplaySize.y / 2)
            )

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(palette.field)

                MetalCanvasHost(readOnly: viewModel, sceneSnapshot: sceneSnapshot, redrawRevision: redrawRevision)
                .id(viewModel.documentRenderGeneration)
                .frame(
                    width: presentation.documentDisplaySize.x,
                    height: presentation.documentDisplaySize.y
                )
                .position(
                    x: documentCenter.x,
                    y: documentCenter.y
                )
                .allowsHitTesting(false)

                if let polygon = visibleCanvasPolygon, polygon.count >= 3 {
                    NavigatorVisibleRegionOverlay(
                        polygon: polygon,
                        presentation: presentation,
                        canvasSize: canvasSize,
                        isDragging: isDraggingViewport
                    )
                    .allowsHitTesting(false)
                }

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if !isDraggingViewport {
                                    isDraggingViewport = true
                                    NSCursor.closedHand.set()
                                }
                                viewModel.centerViewport(
                                    on: navigatorCanvasPoint(
                                        for: value.location,
                                        presentation: presentation
                                    )
                                )
                            }
                            .onEnded { _ in
                                isDraggingViewport = false
                                NSCursor.openHand.set()
                            }
                    )
                    .onHover { hovering in
                        if hovering {
                            NSCursor.openHand.set()
                        } else {
                            NSCursor.arrow.set()
                        }
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private func navigatorCanvasPoint(
        for point: CGPoint,
        presentation: CanvasPresentation
    ) -> CanvasPoint {
        let localX = (point.x - presentation.documentOrigin.x) /
            max(presentation.documentDisplaySize.x, 0.000_001)
        let localY = (point.y - presentation.documentOrigin.y) /
            max(presentation.documentDisplaySize.y, 0.000_001)
        return CanvasPoint(
            x: min(max(localX, 0), 1) * Double(canvasSize.width),
            y: min(max(localY, 0), 1) * Double(canvasSize.height)
        )
    }
}

private struct NavigatorVisibleRegionOverlay: View {
    @Environment(\.interfacePalette) private var palette
    let polygon: [CanvasPoint]
    let presentation: CanvasPresentation
    let canvasSize: CanvasSize
    let isDragging: Bool

    var body: some View {
        let regionPath = Path { path in
            guard let first = polygon.first else { return }
            path.move(to: mappedPoint(for: first))
            for point in polygon.dropFirst() {
                path.addLine(to: mappedPoint(for: point))
            }
            path.closeSubpath()
        }
        regionPath
            .fill(palette.accent.opacity(isDragging ? 0.16 : 0.08))
            .overlay(
                regionPath.stroke(Color.black.opacity(0.72), lineWidth: 3)
            )
            .overlay(
                regionPath.stroke(palette.accent.opacity(0.98), lineWidth: isDragging ? 2 : 1.5)
            )
    }

    private func mappedPoint(for point: CanvasPoint) -> CGPoint {
        let x = presentation.documentOrigin.x + (point.x / Double(canvasSize.width)) * presentation.documentDisplaySize.x
        let y = presentation.documentOrigin.y + (point.y / Double(canvasSize.height)) * presentation.documentDisplaySize.y
        return CGPoint(x: x, y: y)
    }
}
