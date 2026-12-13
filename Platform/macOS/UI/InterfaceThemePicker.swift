import SwiftUI

struct InterfaceThemePicker: View {
    @AppStorage(InterfaceTheme.preferenceKey) private var selection: InterfaceTheme = .black
    @Environment(\.interfacePalette) private var palette
    @State private var hovered: InterfaceTheme?

    var body: some View {
        HStack(spacing: 12) {
            ForEach(InterfaceTheme.allCases) { theme in
                let selected = theme == selection
                Button {
                    selection = theme
                } label: {
                    VStack(spacing: 0) {
                        workspaceSample(theme.palette)
                        HStack {
                            Text(theme.title).font(.system(size: 13, weight: .medium))
                            Spacer()
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? palette.link : palette.disabled)
                        }
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(hovered == theme ? palette.hover : palette.panel)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(selected ? palette.link : palette.border, lineWidth: selected ? 2 : 1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in hovered = inside ? theme : nil }
                .accessibilityLabel(theme.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("artflex.theme." + theme.rawValue)
            }
        }
    }

    // The sample paper stays white in every preview, just like a new document.
    private func workspaceSample(_ colors: InterfacePalette) -> some View {
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                Circle().fill(colors.accent).frame(width: 6, height: 6)
                Capsule().fill(colors.muted).frame(width: 24, height: 3)
                Spacer()
                Capsule().fill(colors.muted).frame(width: 12, height: 3)
            }.padding(.horizontal, 9).frame(height: 15).background(colors.header)
            HStack(spacing: 1) {
                VStack(spacing: 4) {
                    ForEach(0..<3) { index in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(index == 0 ? colors.accent : colors.button)
                            .frame(width: 20, height: 8)
                    }
                }.frame(width: 34, height: 52).background(colors.sidebar)
                Rectangle().fill(Color.white)
                    .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
                    .frame(maxWidth: 64, maxHeight: 36)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(colors.backdrop)
                VStack(spacing: 5) {
                    Capsule().fill(colors.muted).frame(width: 22, height: 3)
                    Capsule().fill(colors.accent).frame(width: 22, height: 3)
                    RoundedRectangle(cornerRadius: 2).fill(colors.button).frame(width: 22, height: 12)
                }.frame(width: 38, height: 52).background(colors.sidebar)
            }.frame(height: 52)
        }
        .background(colors.divider)
        .accessibilityHidden(true)
    }
}
