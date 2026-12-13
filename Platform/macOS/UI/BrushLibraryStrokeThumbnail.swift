import SwiftUI

/// One serial utility queue prevents a scrolling grid from blocking the main
/// thread or starting a GPU job for every cell at once. NSCache is owned by the
/// existing rasterizer; image state belongs to this cell's exact saved brush.
private enum BrushLibraryThumbnailLoader {
    static let queue = DispatchQueue(label: "ArtFlex.brush-library-thumbnails", qos: .utility)

    static func image(for brush: BrushSettings) async -> CGImage? {
        let cancellation = WorkCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    guard !cancellation.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let image = StageOneBrushPreviewRasterizer.libraryStrokePreviewImage(for: brush)
                    continuation.resume(returning: cancellation.isCancelled ? nil : image)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

struct BrushLibraryStrokeThumbnail: View {
    @Environment(\.interfacePalette) private var palette
    let brush: BrushSettings
    @State private var image: CGImage?
    @State private var didFinish = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .foregroundStyle(palette.text)
            } else if didFinish {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: brush) {
            image = nil
            didFinish = false
            let rendered = await BrushLibraryThumbnailLoader.image(for: brush)
            guard !Task.isCancelled else { return }
            image = rendered
            didFinish = true
        }
    }
}

/// Shared by the drawing library and the profile picker so saved brushes look
/// the same in both places.
struct BrushLibraryPresetArtwork: View {
    @Environment(\.interfacePalette) private var palette
    let preset: BrushPreset

    var body: some View {
        GeometryReader { geometry in
            let cellSide = min(geometry.size.width, geometry.size.height)
            let previewSide = cellSide * 0.80
            let glyphSide = max(14, cellSide * 0.18)

            ZStack(alignment: .bottomTrailing) {
                BrushLibraryStrokeThumbnail(brush: preset.brush)
                    .frame(width: previewSide, height: previewSide)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.leading, cellSide * 0.02)
                    .padding(.top, cellSide * 0.02)

                brushPreviewGlyph(for: preset.brush, ink: palette.text, maxExtent: glyphSide)
                    .frame(width: glyphSide, height: glyphSide)
                    .padding(.trailing, cellSide * 0.09)
                    .padding(.bottom, cellSide * 0.07)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .overlay {
            if let tag = preset.colorTag { brushColorTagCorner(tag) }
        }
        .overlay(alignment: .topTrailing) {
            if preset.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.yellow)
                    .padding(5)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

func brushColorTagCorner(_ tag: BrushColorTag) -> some View {
    GeometryReader { geometry in
        let side = min(geometry.size.width, geometry.size.height)
        let dotSize = max(6, side * 0.14)
        Circle()
            .fill(colorForBrushTag(tag))
            .frame(width: dotSize, height: dotSize)
            .position(x: dotSize * 0.5 + side * 0.12, y: side - dotSize * 0.5 - side * 0.10)
    }
}

func colorForBrushTag(_ tag: BrushColorTag) -> Color {
    switch tag {
    case .red: return Color(red: 0.90, green: 0.22, blue: 0.21)
    case .orange: return Color(red: 0.95, green: 0.55, blue: 0.15)
    case .yellow: return Color(red: 0.95, green: 0.85, blue: 0.20)
    case .green: return Color(red: 0.30, green: 0.78, blue: 0.30)
    case .cyan: return Color(red: 0.20, green: 0.78, blue: 0.82)
    case .blue: return Color(red: 0.25, green: 0.45, blue: 0.90)
    case .purple: return Color(red: 0.65, green: 0.30, blue: 0.85)
    }
}

private func brushPreviewGlyph(
    for brush: BrushSettings,
    ink: Color,
    maxExtent: Double = 52
) -> some View {
    let normalizedSize = min(max(Double(brush.size) / 64.0, 0.22), 1.0)
    let baseExtent = min(maxExtent, 34.0 + (18.0 * normalizedSize))
    let stampResolution = previewRasterResolution(
        for: baseExtent,
        minimum: 40,
        maximum: 96,
        scale: 1.8
    )
    let previewImage = bestEffortStampPreviewImage(
        for: brush,
        resolution: stampResolution
    )

    return ZStack {
        if let previewImage {
            Image(decorative: previewImage, scale: 1)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(ink)
                .frame(width: baseExtent, height: baseExtent)
        } else {
            RoundedRectangle(cornerRadius: max(8, baseExtent * 0.22))
                .fill(ink.opacity(0.10))
                .frame(width: baseExtent, height: baseExtent)
        }
    }
}

func previewRasterResolution(
    for displayExtent: Double,
    minimum: Int,
    maximum: Int,
    scale: Double
) -> Int {
    let proposed = Int(ceil(max(displayExtent, 1) * scale))
    return min(max(proposed, minimum), maximum)
}

func compactPreviewFallbackResolution(for resolution: Int) -> Int? {
    let fallback = max(24, min(resolution / 2, 40))
    return fallback < resolution ? fallback : nil
}

func bestEffortStampPreviewImage(
    for brush: BrushSettings,
    resolution: Int
) -> CGImage? {
    if let image = StageOneBrushPreviewRasterizer.stampImage(
        for: brush,
        resolution: resolution
    ) {
        return image
    }

    guard let fallbackResolution = compactPreviewFallbackResolution(for: resolution) else {
        return nil
    }

    return StageOneBrushPreviewRasterizer.stampImage(
        for: brush,
        resolution: fallbackResolution
    )
}
