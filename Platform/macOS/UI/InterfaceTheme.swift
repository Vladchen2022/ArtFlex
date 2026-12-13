import SwiftUI

/// Application preference only. Document pixels, working color spaces, swatches
/// and artwork previews never take their colors from this palette.
enum InterfaceTheme: String, CaseIterable, Identifiable {
    case black, graphite, light, paper

    static let preferenceKey = "artflex.interface.theme"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .black: "深黑色"
        case .graphite: "深灰色"
        case .light: "浅色"
        case .paper: "米白色"
        }
    }

    var scheme: ColorScheme {
        switch self {
        case .black, .graphite: .dark
        case .light, .paper: .light
        }
    }

    var palette: InterfacePalette {
        switch self {
        case .black: .original
        case .graphite: .graphite
        case .light: .light
        case .paper: .paper
        }
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(.sRGB, red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct InterfacePalette: Equatable {
    let window, header, sidebar, panel, raised, dialog, field: Color
    let button, hover, border, divider: Color
    let text, muted, disabled: Color
    let accent, onAccent, link, selection, selectionText: Color
    let backdrop, grid, majorGrid: Color

    static let original = Self(
        window: Color(rgb: 0x1C1C1F), header: Color(rgb: 0x212124), sidebar: Color(rgb: 0x1F1F21),
        panel: .white.opacity(0.06), raised: .white.opacity(0.04), dialog: Color(rgb: 0x1F1F21),
        field: .black.opacity(0.16), button: .white.opacity(0.08), hover: .white.opacity(0.14),
        border: .white.opacity(0.08), divider: .white.opacity(0.08),
        text: .white.opacity(0.92), muted: .white.opacity(0.68), disabled: .white.opacity(0.44),
        accent: .accentColor, onAccent: .white, link: .accentColor,
        selection: .accentColor.opacity(0.22), selectionText: .white,
        backdrop: Color(rgb: 0x888888), grid: .white.opacity(0.08), majorGrid: .white.opacity(0.16)
    )

    // sRGB colors sampled from Eidory's Qt widgets and theme_colors.py.
    static let graphite = Self(
        window: Color(rgb: 0x38373C), header: Color(rgb: 0x38373C), sidebar: Color(rgb: 0x3E3E43),
        panel: Color(rgb: 0x484B4D), raised: Color(rgb: 0x3E3E43), dialog: Color(rgb: 0x424547),
        field: Color(rgb: 0x2A2A2E), button: Color(rgb: 0x4D4E50), hover: Color(rgb: 0x4F4E54),
        border: Color(rgb: 0x58595B), divider: Color(rgb: 0x505055),
        text: Color(rgb: 0xF8F9FB), muted: Color(rgb: 0xC5C7C8), disabled: Color(rgb: 0x8F9093),
        accent: Color(rgb: 0x1A70C9), onAccent: Color(rgb: 0xF8F9FB), link: Color(rgb: 0x83BFFF),
        selection: Color(rgb: 0x515157), selectionText: Color(rgb: 0xF8F9FB),
        backdrop: Color(rgb: 0x38373C), grid: Color(rgb: 0x3E3E43), majorGrid: Color(rgb: 0x515157)
    )

    static let light = Self(
        window: .white, header: .white, sidebar: Color(rgb: 0xF9F9F9),
        panel: .white, raised: Color(rgb: 0xF3F3F3), dialog: Color(rgb: 0xFBFBFB),
        field: Color(rgb: 0xFCFCFC), button: Color(rgb: 0xEFEFEF), hover: Color(rgb: 0xEAEAEA),
        border: Color(rgb: 0xDBDBDB), divider: Color(rgb: 0xD9D9D9),
        text: Color(rgb: 0x333335), muted: Color(rgb: 0x6D6D6F), disabled: Color(rgb: 0x929294),
        accent: Color(rgb: 0x2172E7), onAccent: .white, link: Color(rgb: 0x0064C8),
        selection: Color(rgb: 0xE5E5E5), selectionText: Color(rgb: 0x333335),
        backdrop: .white, grid: Color(rgb: 0xF3F3F3), majorGrid: Color(rgb: 0xDBDBDB)
    )

    static let paper = Self(
        window: Color(rgb: 0xF3EEE4), header: Color(rgb: 0xFBF8F1), sidebar: Color(rgb: 0xF3EEE4),
        panel: Color(rgb: 0xFBF8F1), raised: Color(rgb: 0xEAE2D5), dialog: Color(rgb: 0xF3EEE4),
        field: Color(rgb: 0xFBF8F1), button: Color(rgb: 0xE9DFD0), hover: Color(rgb: 0xDED1BD),
        border: Color(rgb: 0xBDB09B), divider: Color(rgb: 0xD8CCB8),
        text: Color(rgb: 0x3A3228), muted: Color(rgb: 0x6D6050), disabled: Color(rgb: 0x8C7E6C),
        accent: Color(rgb: 0x96582F), onAccent: .white, link: Color(rgb: 0x80502D),
        selection: Color(rgb: 0xE9D7BD), selectionText: Color(rgb: 0x5C381F),
        backdrop: Color(rgb: 0xF2ECDF), grid: Color(rgb: 0xE9E1D2), majorGrid: Color(rgb: 0xD8CCB8)
    )
}

private struct InterfacePaletteKey: EnvironmentKey {
    static let defaultValue = InterfacePalette.original
}

extension EnvironmentValues {
    var interfacePalette: InterfacePalette {
        get { self[InterfacePaletteKey.self] }
        set { self[InterfacePaletteKey.self] = newValue }
    }
}

/// Each independent hosting root observes the same setting. Changing the
/// environment keeps canvas views, current tools and document sessions alive.
private struct InterfaceAppearance: ViewModifier {
    @AppStorage(InterfaceTheme.preferenceKey) private var theme: InterfaceTheme = .black

    func body(content: Content) -> some View {
        content
            .environment(\.interfacePalette, theme.palette)
            .font(.system(size: 13))
            .tint(theme == .black ? nil : theme.palette.accent)
            .preferredColorScheme(theme.scheme)
    }
}

extension View {
    func artFlexAppearance() -> some View { modifier(InterfaceAppearance()) }
}
