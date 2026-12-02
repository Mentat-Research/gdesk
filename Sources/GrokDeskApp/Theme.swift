import AppKit
import GrokDeskCore
import SwiftUI

/// Warm neutrals with one amber accent. Every colour the app draws comes from here.
struct DeskPalette: Equatable {
    var isDark: Bool

    var canvas: Color
    var sidebar: Color
    var elevated: Color
    var bubble: Color
    var field: Color
    var hover: Color
    var selected: Color
    var hairline: Color
    var border: Color
    var borderStrong: Color

    var primary: Color
    var secondary: Color
    var tertiary: Color

    /// Filled controls: the send button and the default button.
    var ink: Color
    var inkText: Color

    var accent: Color
    var accentText: Color

    var code: Color
    var codeInline: Color

    var danger: Color
    var success: Color
    var shadow: Color

    static func resolve(_ appearance: DeskAppearance) -> DeskPalette {
        appearance == .dark ? dark : light
    }

    static let light = DeskPalette(
        isDark: false,
        canvas: Color(hex: 0xFBFAF7),
        sidebar: Color(hex: 0xF3F1EC),
        elevated: Color(hex: 0xFFFFFF),
        bubble: Color(hex: 0xEEEBE4),
        field: Color.black.opacity(0.045),
        hover: Color.black.opacity(0.045),
        selected: Color.black.opacity(0.08),
        hairline: Color.black.opacity(0.08),
        border: Color.black.opacity(0.12),
        borderStrong: Color.black.opacity(0.22),
        primary: Color(hex: 0x1F1E1B),
        // The quietest text still has to be read. Both greys clear 4.5:1 on the
        // canvas, the sidebar and the cards, with a step left between them.
        secondary: Color(hex: 0x55524B),
        tertiary: Color(hex: 0x716E66),
        ink: Color(hex: 0x1F1E1B),
        inkText: Color(hex: 0xFBFAF7),
        accent: Color(hex: 0xC98A1E),
        accentText: Color(hex: 0x94600A),
        code: Color(hex: 0xF4F2EC),
        codeInline: Color.black.opacity(0.06),
        danger: Color(hex: 0xBE3F2B),
        success: Color(hex: 0x3B8558),
        shadow: Color.black.opacity(0.07)
    )

    static let dark = DeskPalette(
        isDark: true,
        canvas: Color(hex: 0x262624),
        sidebar: Color(hex: 0x1E1E1C),
        elevated: Color(hex: 0x30302D),
        bubble: Color(hex: 0x363633),
        field: Color.white.opacity(0.06),
        hover: Color.white.opacity(0.055),
        selected: Color.white.opacity(0.10),
        hairline: Color.white.opacity(0.08),
        border: Color.white.opacity(0.12),
        borderStrong: Color.white.opacity(0.24),
        primary: Color(hex: 0xEDEAE3),
        secondary: Color(hex: 0xBAB7AE),
        tertiary: Color(hex: 0x9A978E),
        ink: Color(hex: 0xEDEAE3),
        inkText: Color(hex: 0x1E1E1C),
        accent: Color(hex: 0xE2AE57),
        accentText: Color(hex: 0xE8BB6C),
        code: Color(hex: 0x1D1D1B),
        codeInline: Color.white.opacity(0.09),
        danger: Color(hex: 0xE8735F),
        success: Color(hex: 0x74C194),
        shadow: Color.black.opacity(0.28)
    )
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

/// Palette plus the reader's type choices, passed down the view tree.
struct DeskStyle: Equatable {
    var palette: DeskPalette
    var fontSize: CGFloat
    var serif: Bool

    static let fallback = DeskStyle(palette: .light, fontSize: 14, serif: true)

    /// Body face for Grok's replies.
    func prose(_ scale: CGFloat = 1, weight: Font.Weight = .regular) -> Font {
        .system(size: (fontSize * scale).rounded(), weight: weight, design: serif ? .serif : .default)
    }

    var proseLineSpacing: CGFloat { (fontSize * (serif ? 0.38 : 0.34)).rounded() }

    func mono(_ delta: CGFloat = -1) -> Font {
        .system(size: fontSize + delta, design: .monospaced)
    }
}

private struct DeskStyleKey: EnvironmentKey {
    static let defaultValue = DeskStyle.fallback
}

extension EnvironmentValues {
    var deskStyle: DeskStyle {
        get { self[DeskStyleKey.self] }
        set { self[DeskStyleKey.self] = newValue }
    }
}

extension Font {
    /// Interface text: labels, rows, buttons.
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    static func code(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

/// The measure of the reading column, shared by the transcript and the composer.
enum Layout {
    static let column: CGFloat = 760
    static let gutter: CGFloat = 32
}

// MARK: Controls

struct IconButton: View {
    let symbol: String
    var size: CGFloat = 14
    var help: String = ""
    let action: () -> Void

    @Environment(\.deskStyle) private var style
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(hovering ? style.palette.primary : style.palette.secondary)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering ? style.palette.hover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Filled default button.
struct InkButtonStyle: ButtonStyle {
    @Environment(\.deskStyle) private var style
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ui(13, .medium))
            .foregroundStyle(style.palette.inkText)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(style.palette.ink.opacity(configuration.isPressed ? 0.78 : 1))
            )
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

/// Outlined secondary button.
struct QuietButtonStyle: ButtonStyle {
    @Environment(\.deskStyle) private var style
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.ui(13, .medium))
            .foregroundStyle(style.palette.primary)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(configuration.isPressed ? style.palette.selected : style.palette.hover.opacity(0.001))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(style.palette.border, lineWidth: 1)
            )
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

/// The app mark, drawn rather than loaded so it is sharp at any size.
struct LogoMark: View {
    var size: CGFloat = 64

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        ZStack {
            shape.fill(
                LinearGradient(
                    colors: [Color(hex: 0x3D3C38), Color(hex: 0x1B1B19)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.24), Color.white.opacity(0.04)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: max(0.5, size * 0.012)
            )
            HStack(alignment: .center, spacing: size * 0.045) {
                Text(verbatim: "G")
                    .font(.system(size: size * 0.6, weight: .semibold, design: .serif))
                    .foregroundStyle(Color(hex: 0xF5F0E6))
                Capsule()
                    .fill(Color(hex: 0xE2AE57))
                    .frame(width: size * 0.075, height: size * 0.4)
            }
            .offset(x: size * 0.01)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
