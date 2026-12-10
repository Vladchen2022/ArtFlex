import AppKit

enum BrushTipMaskBuilder {
    private static let brushTipMaskResolution = 256
    private static let brushTipMaskThreshold: UInt8 = 16
    private static let brushTipCanonicalPadding = 4
    private static let brushTipGuideMassThresholdFraction = 0.08
    private static let brushTipEnvelopeDilationPasses = 6
    private static let brushTipEnvelopeErosionPasses = 3

    static func makeBrushTipMaskData(from image: NSImage) -> Data? {
        makeBrushTipMaskPair(from: image)?.detail
    }

    static func makeBrushTipMaskPair(from image: NSImage) -> (detail: Data, envelope: Data)? {
        makeBrushTipMaskPair(from: image, options: BrushTipImageImportOptions())
    }

    static func makeBrushTipMaskPair(
        from image: NSImage,
        options: BrushTipImageImportOptions
    ) -> (detail: Data, envelope: Data)? {
        guard
            let source = extractedMaskBytes(from: image, options: options)
        else {
            return nil
        }

        let cropped: (bytes: [UInt8], width: Int, height: Int)
        if options.cropsToContent,
           let detectedBounds = contentBoundsIgnoringThinGuides(
               mask: source.bytes,
               width: source.width,
               height: source.height
           ) {
            let expandedBounds = detectedBounds.insetBy(
                dx: -CGFloat(Self.brushTipCanonicalPadding),
                dy: -CGFloat(Self.brushTipCanonicalPadding)
            )
            cropped = cropMaskBytes(
                source.bytes,
                width: source.width,
                height: source.height,
                bounds: expandedBounds
            )
        } else {
            cropped = source
        }

        guard let detail = resampledSquareMaskData(
            from: cropped.bytes,
            width: cropped.width,
            height: cropped.height,
            targetResolution: Self.brushTipMaskResolution
        ) else {
            return nil
        }
        guard let envelope = makeEnvelopeMaskData(from: detail) else {
            return nil
        }
        return (detail: detail, envelope: envelope)
    }

    private static func extractedMaskBytes(
        from image: NSImage,
        options: BrushTipImageImportOptions = BrushTipImageImportOptions()
    ) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else {
            return nil
        }

        let width = max(cgImage.width, 1)
        let height = max(cgImage.height, 1)
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: width * height * bytesPerPixel)

        guard let context = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var darknessMask = [UInt8](repeating: 0, count: width * height)
        var alphaMask = [UInt8](repeating: 0, count: width * height)
        var darknessMass = 0.0
        var alphaMass = 0.0
        var hasMeaningfulTransparency = false
        for index in 0..<(width * height) {
            let offset = index * bytesPerPixel
            let red = Double(rgba[offset])
            let green = Double(rgba[offset + 1])
            let blue = Double(rgba[offset + 2])
            let alpha = Double(rgba[offset + 3]) / 255.0
            let luminance = (0.299 * red) + (0.587 * green) + (0.114 * blue)
            let darkness = (255.0 - luminance) * alpha
            let darknessByte = UInt8(clamping: Int(darkness.rounded()))
            let alphaByte = rgba[offset + 3]
            darknessMask[index] = darknessByte
            alphaMask[index] = alphaByte
            darknessMass += Double(darknessByte)
            alphaMass += Double(alphaByte)
            hasMeaningfulTransparency = hasMeaningfulTransparency || alphaByte < 250
        }

        let interpretation: BrushTipImageInterpretation
        switch options.interpretation {
        case .automatic:
            interpretation = hasMeaningfulTransparency && darknessMass < alphaMass * 0.35
                ? .alpha
                : .luminance
        case .luminance, .alpha:
            interpretation = options.interpretation
        }

        var mask = interpretation == .alpha ? alphaMask : darknessMask
        if options.isInverted {
            for index in mask.indices {
                let alpha = alphaMask[index]
                if interpretation == .luminance {
                    mask[index] = UInt8(clamping: max(0, Int(alpha) - Int(mask[index])))
                } else {
                    mask[index] = 255 - mask[index]
                }
            }
        }
        if options.usesThreshold {
            let threshold = UInt8(clamping: Int((min(max(options.threshold, 0), 1) * 255).rounded()))
            for index in mask.indices {
                mask[index] = mask[index] >= threshold ? 255 : 0
            }
        }

        return (mask, width, height)
    }

    private static func contentBoundsIgnoringThinGuides(
        mask: [UInt8],
        width: Int,
        height: Int
    ) -> CGRect? {
        guard
            width > 0,
            height > 0,
            mask.count == width * height
        else {
            return nil
        }

        var rowMass = [Double](repeating: 0, count: height)
        var colMass = [Double](repeating: 0, count: width)

        for y in 0..<height {
            let rowOffset = y * width
            for x in 0..<width {
                let value = Double(mask[rowOffset + x])
                rowMass[y] += value
                colMass[x] += value
            }
        }

        guard
            let maxRowMass = rowMass.max(), maxRowMass > 0,
            let maxColMass = colMass.max(), maxColMass > 0
        else {
            return nil
        }

        let rowThreshold = maxRowMass * Self.brushTipGuideMassThresholdFraction
        let colThreshold = maxColMass * Self.brushTipGuideMassThresholdFraction

        guard
            let rowRange = dominantMassRun(in: rowMass, threshold: rowThreshold),
            let colRange = dominantMassRun(in: colMass, threshold: colThreshold)
        else {
            return nil
        }

        return CGRect(
            x: colRange.lowerBound,
            y: rowRange.lowerBound,
            width: colRange.upperBound - colRange.lowerBound + 1,
            height: rowRange.upperBound - rowRange.lowerBound + 1
        )
    }

    private static func dominantMassRun(in masses: [Double], threshold: Double) -> ClosedRange<Int>? {
        var bestRange: ClosedRange<Int>?
        var bestLength = 0
        var bestMass = 0.0
        var index = 0

        while index < masses.count {
            guard masses[index] > threshold else {
                index += 1
                continue
            }

            let start = index
            var totalMass = 0.0
            while index < masses.count, masses[index] > threshold {
                totalMass += masses[index]
                index += 1
            }

            let end = index - 1
            let length = end - start + 1
            if length > bestLength || (length == bestLength && totalMass > bestMass) {
                bestRange = start...end
                bestLength = length
                bestMass = totalMass
            }
        }

        return bestRange
    }

    private static func cropMaskBytes(
        _ bytes: [UInt8],
        width: Int,
        height: Int,
        bounds: CGRect
    ) -> (bytes: [UInt8], width: Int, height: Int) {
        guard width > 0, height > 0 else {
            return (bytes, width, height)
        }

        let minX = max(0, Int(floor(bounds.minX)))
        let minY = max(0, Int(floor(bounds.minY)))
        let maxX = min(width - 1, Int(ceil(bounds.maxX)) - 1)
        let maxY = min(height - 1, Int(ceil(bounds.maxY)) - 1)
        guard maxX >= minX, maxY >= minY else {
            return (bytes, width, height)
        }
        let croppedWidth = maxX - minX + 1
        let croppedHeight = maxY - minY + 1
        var cropped = [UInt8](repeating: 0, count: croppedWidth * croppedHeight)

        for y in 0..<croppedHeight {
            let sourceOffset = (minY + y) * width
            let destinationOffset = y * croppedWidth
            for x in 0..<croppedWidth {
                cropped[destinationOffset + x] = bytes[sourceOffset + minX + x]
            }
        }

        return (cropped, croppedWidth, croppedHeight)
    }

    private static func resampledSquareMaskData(
        from bytes: [UInt8],
        width: Int,
        height: Int,
        targetResolution: Int
    ) -> Data? {
        guard width > 0, height > 0, targetResolution > 0 else {
            return nil
        }

        guard
            let colorSpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
            let provider = CGDataProvider(data: Data(bytes) as CFData),
            let sourceImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: width,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        else {
            return nil
        }

        let scale = min(Double(targetResolution) / Double(width), Double(targetResolution) / Double(height))
        let drawWidth = max(1, min(targetResolution, Int(round(Double(width) * scale))))
        let drawHeight = max(1, min(targetResolution, Int(round(Double(height) * scale))))
        let offsetX = (targetResolution - drawWidth) / 2
        let offsetY = (targetResolution - drawHeight) / 2
        var destination = [UInt8](repeating: 0, count: targetResolution * targetResolution)

        guard let context = CGContext(
            data: &destination,
            width: targetResolution,
            height: targetResolution,
            bitsPerComponent: 8,
            bytesPerRow: targetResolution,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: targetResolution, height: targetResolution))
        context.interpolationQuality = .high
        context.draw(
            sourceImage,
            in: CGRect(x: offsetX, y: offsetY, width: drawWidth, height: drawHeight)
        )

        return Data(destination)
    }

    static func makeEnvelopeMaskData(from detailMaskData: Data?) -> Data? {
        guard let detailMaskData else { return nil }
        let resolution = Self.brushTipMaskResolution
        let detailBytes = [UInt8](detailMaskData)
        guard detailBytes.count == resolution * resolution else {
            return nil
        }

        var binary = detailBytes.map { $0 > Self.brushTipMaskThreshold ? UInt8(255) : 0 }
        for _ in 0..<Self.brushTipEnvelopeDilationPasses {
            binary = dilatedMask(binary, resolution: resolution)
        }
        for _ in 0..<Self.brushTipEnvelopeErosionPasses {
            binary = erodedMask(binary, resolution: resolution)
        }
        return Data(boxBlurredMask(binary, resolution: resolution))
    }

    private static func dilatedMask(_ bytes: [UInt8], resolution: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: bytes.count)
        for y in 0..<resolution {
            for x in 0..<resolution {
                var value: UInt8 = 0
                for sampleY in max(0, y - 1)...min(resolution - 1, y + 1) {
                    for sampleX in max(0, x - 1)...min(resolution - 1, x + 1) {
                        value = max(value, bytes[(sampleY * resolution) + sampleX])
                    }
                }
                result[(y * resolution) + x] = value
            }
        }
        return result
    }

    private static func erodedMask(_ bytes: [UInt8], resolution: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: bytes.count)
        for y in 0..<resolution {
            for x in 0..<resolution {
                var value: UInt8 = 255
                for sampleY in max(0, y - 1)...min(resolution - 1, y + 1) {
                    for sampleX in max(0, x - 1)...min(resolution - 1, x + 1) {
                        value = min(value, bytes[(sampleY * resolution) + sampleX])
                    }
                }
                result[(y * resolution) + x] = value
            }
        }
        return result
    }

    private static func boxBlurredMask(_ bytes: [UInt8], resolution: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: bytes.count)
        for y in 0..<resolution {
            for x in 0..<resolution {
                var total = 0
                var count = 0
                for sampleY in max(0, y - 1)...min(resolution - 1, y + 1) {
                    for sampleX in max(0, x - 1)...min(resolution - 1, x + 1) {
                        total += Int(bytes[(sampleY * resolution) + sampleX])
                        count += 1
                    }
                }
                result[(y * resolution) + x] = UInt8(clamping: Int(round(Double(total) / Double(max(count, 1)))))
            }
        }
        return result
    }

}
