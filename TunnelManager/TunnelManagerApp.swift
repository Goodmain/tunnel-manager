import SwiftUI
import ServiceManagement

@main
struct TunnelManagerApp: App {
    @StateObject private var controller = TunnelController()
    @AppStorage("startFavoritesOnLaunch") private var startFavoritesOnLaunch = false

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environmentObject(controller)
                .onAppear {
                    AppTheme.applyStored()
                    TunnelNotifier.requestPermissionIfNeeded()
                    if startFavoritesOnLaunch { controller.startFavorites() }
                }
        } label: {
            StatusBarLabel(status: controller.aggregateStatus)
        }
        .menuBarExtraStyle(.window)
        // LSUIElement apps ship no default main menu, so ⌘C/⌘V/⌘X/⌘A are dead
        // in every text field (can't paste an MFA code). These add the Edit
        // key equivalents to the app's menu; they reach the key window, which
        // is the MenuBarExtra popover or a Settings window when text is focused.
        .commands { TextEditingCommands() }

        Settings {
            SettingsView()
                .environmentObject(controller)
        }
    }
}

/// The four icon states from the design: idle (template), active (tinted
/// count next to a template glyph), connecting (pulse), error (red mark).
///
/// The glyph itself always stays a template image so macOS handles menu
/// bar appearance; only the adjacent text carries state color — this is
/// the approach that avoids the template-strips-tint problem.
struct StatusBarLabel: View {
    let status: TunnelController.AggregateStatus
    @State private var dim = false

    var body: some View {
        HStack(spacing: 3) {
            Image(nsImage: Self.glyph)
                .opacity(dim ? 0.35 : 1.0)

            switch status {
            case .active(let count):
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.tunnelGreen)
            case .error:
                Text("!")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.tunnelRed)
            default:
                EmptyView()
            }
        }
        .onChange(of: status.isConnecting) { _, connecting in
            setBlink(connecting)
        }
        .onAppear { setBlink(status.isConnecting) }
    }

    private func setBlink(_ on: Bool) {
        if on {
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                dim = true
            }
        } else {
            withAnimation(.linear(duration: 0.1)) { dim = false }
        }
    }

    /// 18×18pt explicit size — relying on the asset's intrinsic bitmap size
    /// makes the menu bar scale it unpredictably.
    static let glyph: NSImage = {
        // Three-dot hub mark from the asset catalog; template rendering is
        // declared in the imageset so macOS tints it for light/dark.
        if let image = NSImage(named: "StatusBarIcon") {
            image.size = NSSize(width: 18, height: 18)
            return image
        }
        let fallback = NSImage(
            systemSymbolName: "arrow.left.arrow.right",
            accessibilityDescription: "Tunnel Manager"
        )!.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))!
        fallback.isTemplate = true
        fallback.size = NSSize(width: 18, height: 18)
        return fallback
    }()
}

extension TunnelController.AggregateStatus {
    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }
}
