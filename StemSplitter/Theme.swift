
import SwiftUI

enum Theme {
    static let background = Color.black
    static let surface = Color(hex: 0x16_0506)
    static let surfaceHigh = Color(hex: 0x24_0A0B)
    static let stroke = Color(hex: 0xE42721).opacity(0.35)

    static let accent = Color(hex: 0xE42721)
    static let accentBright = Color(hex: 0xF5362C)
    static let ember = Color(hex: 0xF66C3F)

    static let textPrimary = Color(hex: 0xFFFCFD)
    static let textSecondary = Color(hex: 0xB89A9A)

    static let flame = LinearGradient(
        colors: [ember, accent],
        startPoint: .top,
        endPoint: .bottom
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

struct StudioCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                Theme.surface,
                in: RoundedRectangle(cornerRadius: 16)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Theme.stroke, lineWidth: 1)
            )
            .shadow(
                color: Theme.accent.opacity(0.18),
                radius: 14
            )
    }
}

extension View {
    func studioCard() -> some View {
        modifier(StudioCard())
    }
}
