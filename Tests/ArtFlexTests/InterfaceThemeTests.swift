import Foundation
import SwiftUI
import Testing
@testable import ArtFlex

@MainActor
struct InterfaceThemeTests {
    @Test
    func appearancePreferenceIsLocalAndFallsBackForMissingOrUnknownThemes() throws {
        let domain = "ArtFlex.Themes.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        func preference() -> AppStorage<InterfaceTheme> {
            AppStorage(wrappedValue: .black, InterfaceTheme.preferenceKey, store: defaults)
        }
        #expect(preference().wrappedValue == .black)
        for theme in InterfaceTheme.allCases {
            preference().wrappedValue = theme
            #expect(defaults.string(forKey: InterfaceTheme.preferenceKey) == theme.rawValue)
            #expect(preference().wrappedValue == theme)
        }
        defaults.set("unknown", forKey: InterfaceTheme.preferenceKey)
        #expect(preference().wrappedValue == .black)
    }

    @Test
    func referenceWidgetColorsAreSRGB() {
        for (theme, expected) in [
            (InterfaceTheme.graphite, [0x38373C, 0x424547, 0x4D4E50, 0x2A2A2E, 0xF8F9FB]),
            (.light, [0xFFFFFF, 0xFBFBFB, 0xEFEFEF, 0xFCFCFC, 0x333335]),
            (.paper, [0xF3EEE4, 0xF3EEE4, 0xE9DFD0, 0xFBF8F1, 0x3A3228])
        ] {
            let p = theme.palette
            let actual = [p.window, p.dialog, p.button, p.field, p.text].map { color in
                let rgb = color.resolve(in: EnvironmentValues())
                return [rgb.red, rgb.green, rgb.blue].reduce(0) {
                    ($0 << 8) | Int(($1 * 255).rounded())
                }
            }
            #expect(actual == expected)
        }
    }

    @Test(arguments: [InterfaceTheme.graphite, .light, .paper])
    func foregroundsRemainLegible(theme: InterfaceTheme) {
        func luminance(_ color: Color) -> Double {
            let c = color.resolve(in: EnvironmentValues())
            return 0.2126 * Double(c.linearRed) + 0.7152 * Double(c.linearGreen) + 0.0722 * Double(c.linearBlue)
        }
        func contrast(_ a: Color, _ b: Color) -> Double {
            let x = luminance(a), y = luminance(b)
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        let p = theme.palette
        #expect((theme.scheme == .dark) == (luminance(p.text) > luminance(p.window)))
        for surface in [p.window, p.sidebar, p.header, p.panel, p.button, p.dialog, p.field] {
            #expect(contrast(p.text, surface) >= 4.5)
        }
        #expect(contrast(p.onAccent, p.accent) >= 4.5)
        #expect(contrast(p.selectionText, p.selection) >= 4.5)
        #expect(contrast(p.muted, p.panel) >= 4.5)
        #expect(contrast(p.link, p.dialog) >= 4.5)
    }
}
