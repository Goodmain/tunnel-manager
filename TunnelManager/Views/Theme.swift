import SwiftUI
import AppKit

/// User-selectable appearance: follow macOS, or force light/dark.
enum AppTheme: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    @MainActor static func applyStored() {
        let raw = UserDefaults.standard.string(forKey: "appTheme") ?? AppTheme.system.rawValue
        (AppTheme(rawValue: raw) ?? .system).apply()
    }
}

extension NSColor {
    convenience init(hex: String) {
        var value: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&value)
        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension Color {
    /// Dynamic color resolving per appearance — tracks live theme changes.
    init(light: String, dark: String) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark)
                : NSColor(hex: light)
        })
    }

    /// The state palette from the approved mockups. Light variants are
    /// deeper — pale tints that glow on dark wash out on white.
    static let tunnelGreen = Color(light: "1D9E75", dark: "3DB48A")
    static let tunnelRed   = Color(light: "C43D3C", dark: "E24B4A")
    static let tunnelAmber = Color(light: "B07410", dark: "EF9F27")
}

/// Status dot that blinks while `blinking` is true. Driven by state
/// transitions via onChange — the old one-shot onAppear toggle never
/// fired for rows that appeared idle and connected later.
struct StatusDot: View {
    let color: Color
    let blinking: Bool
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(dim ? 0.25 : 1)
            .onChange(of: blinking) { _, isBlinking in
                setBlink(isBlinking)
            }
            .onAppear { setBlink(blinking) }
    }

    private func setBlink(_ on: Bool) {
        if on {
            withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                dim = true
            }
        } else {
            // A plain withAnimation replaces the repeatForever animation.
            withAnimation(.linear(duration: 0.1)) { dim = false }
        }
    }
}

/// Neutral bordered square icon button (header: settings, quit).
struct IconSquareButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: 30, height: 30)
                .background(
                    Color.primary.opacity(hovered ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.primary.opacity(hovered ? 0.3 : 0.18), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(help)
        // .help is only a pointer tooltip; VoiceOver would otherwise announce
        // the raw SF Symbol name. Give it the human label.
        .accessibilityLabel(help)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) { hovered = hovering }
        }
    }
}

/// Colored bordered action button for tunnel rows — the color announces
/// the consequence: red stop, green play, amber retry.
struct ActionSquareButton: View {
    let state: TunnelState
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 26, height: 26)
                .background(color.opacity(hovered ? 0.22 : 0.10), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .stroke(color.opacity(hovered ? 0.75 : 0.45), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) { hovered = hovering }
        }
    }

    private var icon: String {
        switch state {
        case .active, .connecting: "stop.fill"
        case .error: "arrow.clockwise"
        case .idle: "play.fill"
        }
    }

    private var color: Color {
        switch state {
        case .active, .connecting: .tunnelRed
        case .error: .tunnelAmber
        case .idle: .tunnelGreen
        }
    }

    private var helpText: String {
        switch state {
        case .active, .connecting: "Stop tunnel"
        case .error: "Retry"
        case .idle: "Start tunnel"
        }
    }
}
