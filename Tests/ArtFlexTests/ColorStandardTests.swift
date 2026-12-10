import Foundation
import Testing
@testable import ArtFlex

struct ColorStandardTests {
    @Test(arguments: [1, 4])
    func straightRGBA8MatchesScalarColorForEveryAlphaAndChannel(repetitions: Int) throws {
        let width = 256 * repetitions, height = 256, rowBytes = width * 4 + 7
        var source = Data(repeating: 173, count: rowBytes * height)
        var expected = Data(count: width * height * 4)
        source.withUnsafeMutableBytes { (src: UnsafeMutableRawBufferPointer) in
            expected.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                for y in 0..<height {
                    let alpha = UInt8(y)
                    func straight(_ channel: UInt8) -> UInt8 {
                        if alpha == 0 { return 0 }
                        if alpha == 255 { return channel }
                        let linear = LinearPremultipliedColor.srgbChannelToLinear(Float(channel) / 255)
                        let encoded = LinearPremultipliedColor.linearChannelToSRGB(linear * 255 / Float(alpha))
                        return UInt8(clamping: Int((encoded * 255).rounded()))
                    }
                    for x in 0..<width {
                        let i = y * rowBytes + x * 4, j = (y * width + x) * 4
                        let b = UInt8(truncatingIfNeeded: x), g = b &+ 73, r = 255 - b
                        src[i] = b; src[i + 1] = g; src[i + 2] = r; src[i + 3] = alpha
                        dst[j] = straight(r); dst[j + 1] = straight(g); dst[j + 2] = straight(b); dst[j + 3] = alpha
                    }
                }
            }
        }
        let actual = try CanvasPixelCodec.straightRGBA8(fromCanvasBGRA: source, width: width,
                                                       height: height, bytesPerRow: rowBytes)
        #expect(actual == expected)
    }

    @Test
    func stageOneColorStandardMatchesSpec() {
        let standard = ArtColorStandard.stageOneDefault

        #expect(standard.pixelFormat == .rgba8)
        #expect(standard.alphaMode == .premultiplied)
        #expect(standard.colorSpace == .sRGB)
    }

    @Test
    func premultipliedColorMultipliesRGBByAlpha() {
        let color = RGBAColor(red: 0.8, green: 0.5, blue: 0.25, alpha: 0.5)
        let premultiplied = color.premultiplied

        #expect(premultiplied.red == 0.4)
        #expect(premultiplied.green == 0.25)
        #expect(premultiplied.blue == 0.125)
        #expect(premultiplied.alpha == 0.5)
    }

    @Test
    func semiTransparentRedOverWhiteBecomesLightPink() {
        let red = RGBAColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        let composited = LinearPremultipliedColor(srgbPremultiplied: red.premultiplied)
            .composited(over: .white)
            .srgbUnpremultipliedOverOpaqueBackground

        #expect(abs(composited.red - 0.862) < 0.02)
        #expect(abs(composited.green - 0.735) < 0.02)
        #expect(abs(composited.blue - 0.735) < 0.02)
    }

    @Test
    func semiTransparentRedOverBlackStaysDarkRed() {
        let red = RGBAColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        let composited = LinearPremultipliedColor(srgbPremultiplied: red.premultiplied)
            .composited(over: .black)
            .srgbUnpremultipliedOverOpaqueBackground

        #expect(abs(composited.red - 0.5) < 0.02)
        #expect(composited.green < 0.01)
        #expect(composited.blue < 0.01)
    }

    @Test
    func complementaryPaletteEntriesReduceSaturationByHalf() throws {
        let baseHSV = HSVColor(h: 12, s: 0.9, v: 0.7)
        let state = ColorPanelState(
            mode: .blocks,
            baseHSV: baseHSV,
            basePaletteHSV: [baseHSV, baseHSV],
            baseSource: .synced,
            baseName: "",
            contrast: 50,
            contrastHue: 100,
            snapThreeStops: false,
            blocksLightness: 50,
            blocksSaturation: 100,
            pickerLightness: 50,
            pickerSaturation: 100,
            pickerHue: 0,
            pickerX: 0,
            pickerY: 1,
            lightingHue: 0,
            lightingStrength: 0
        )

        let renderedPalette = ColorBlocksEngine.renderPalette(for: state)
        let minimumRenderedSaturation = try #require(
            renderedPalette
                .map { ColorBlocksEngine.rgbToHsv($0).s }
                .min()
        )

        #expect(minimumRenderedSaturation <= baseHSV.s * 0.62)
        #expect(minimumRenderedSaturation >= baseHSV.s * 0.48)
    }

    @Test
    func pngFlattenLookupMatchesReferenceColorConversionForEveryBytePair() {
        for alphaByte in UInt8.min...UInt8.max {
            let alpha = Float(alphaByte) / 255
            for channelByte in UInt8.min...UInt8.max {
                let sourceLinear = LinearPremultipliedColor.srgbChannelToLinear(
                    Float(channelByte) / 255
                )
                let expectedSRGB = LinearPremultipliedColor.linearChannelToSRGB(
                    sourceLinear + (1 - alpha)
                )
                let expected = UInt8(clamping: Int((expectedSRGB * 255).rounded()))
                #expect(
                    OpaqueCanvasImage.debugFlattenedOpaqueChannel(
                        srgbPremultipliedByte: channelByte,
                        alphaByte: alphaByte
                    ) == expected
                )
            }
        }
    }
}
