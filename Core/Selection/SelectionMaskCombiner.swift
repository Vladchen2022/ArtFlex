import Foundation

/// Shared alpha-mask operations. Fractional coverage survives feathering and anti-aliasing.
enum SelectionMaskCombiner {
    struct Patch: Sendable, Equatable {
        var originX: Int
        var originY: Int
        var width: Int
        var height: Int
        var alphaBytes: Data
    }

    static func combineBounded(
        base: SelectionMaskData?,
        incoming: Patch,
        canvasWidth: Int,
        canvasHeight: Int,
        mode: SelectionCombineMode
    ) -> SelectionShape {
        combineBounded(base: base, incoming: SelectionMaskData(
            canvasWidth: canvasWidth, canvasHeight: canvasHeight, patch: incoming
        ), mode: mode)
    }

    static func combineBounded(
        base: SelectionMaskData?,
        incoming: SelectionMaskData,
        mode: SelectionCombineMode
    ) -> SelectionShape {
        let empty = SelectionMaskData(canvasWidth: incoming.canvasWidth,
                                      canvasHeight: incoming.canvasHeight, alphaBytes: Data())
        guard mode != .replace else { return .mask(incoming) }
        guard let base, base.canvasWidth == incoming.canvasWidth, base.canvasHeight == incoming.canvasHeight,
              let baseRegion = base.storageRegion else {
            return .mask(mode == .add ? incoming : empty)
        }
        guard let incomingRegion = incoming.storageRegion else {
            return .mask(mode == .intersect ? empty : base)
        }
        let overlap = baseRegion.intersection(with: incomingRegion)
        let resultRegion: PixelRegion
        switch mode {
        case .replace:
            return .mask(incoming)
        case .add:
            resultRegion = baseRegion.union(incomingRegion)
        case .subtract:
            guard overlap != nil else { return .mask(base) }
            resultRegion = baseRegion
        case .intersect:
            guard let overlap else { return .mask(empty) }
            resultRegion = overlap
        }

        let changedRegion = mode == .add ? incomingRegion : overlap ?? resultRegion
        var pixels = base.alphaBytes(in: resultRegion)
        let source = incoming.patch.alphaBytes
        pixels.withUnsafeMutableBytes { destinationRaw in
            source.withUnsafeBytes { sourceRaw in
                let destination = destinationRaw.bindMemory(to: UInt8.self)
                let source = sourceRaw.bindMemory(to: UInt8.self)
                for y in changedRegion.originY..<changedRegion.maxY {
                    let destinationRow = (y - resultRegion.originY) * resultRegion.width
                    let sourceRow = (y - incomingRegion.originY) * incomingRegion.width
                    for x in changedRegion.originX..<changedRegion.maxX {
                        let index = destinationRow + x - resultRegion.originX
                        let new = source[sourceRow + x - incomingRegion.originX]
                        let old = destination[index]
                        switch mode {
                        case .replace: destination[index] = new
                        case .add: destination[index] = max(old, new)
                        case .subtract: destination[index] = UInt8((Int(old) * (255 - Int(new)) + 127) / 255)
                        case .intersect: destination[index] = UInt8((Int(old) * Int(new) + 127) / 255)
                        }
                    }
                }
            }
        }
        return .mask(canvasWidth: incoming.canvasWidth, canvasHeight: incoming.canvasHeight,
                     patch: .init(originX: resultRegion.originX, originY: resultRegion.originY,
                                  width: resultRegion.width, height: resultRegion.height, alphaBytes: pixels))
    }
}
