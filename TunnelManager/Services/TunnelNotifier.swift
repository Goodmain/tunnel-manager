import Foundation
import UserNotifications

/// Delivers user notifications on tunnel state transitions. Honors the
/// "Tunnel connected or dropped" toggle in General settings.
enum TunnelNotifier {

    /// macOS suppresses banners while the posting app is frontmost — and
    /// tunnel state changes happen right after clicking play in the popover,
    /// i.e. exactly while this app is active. This delegate opts into
    /// showing banners in the foreground; without it a menu bar app
    /// effectively never displays its own notifications.
    final class ForegroundPresenter: NSObject, UNUserNotificationCenterDelegate {
        static let shared = ForegroundPresenter()
        func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            willPresent notification: UNNotification
        ) async -> UNNotificationPresentationOptions {
            [.banner, .sound]
        }
    }

    static func requestPermissionIfNeeded() {
        UNUserNotificationCenter.current().delegate = ForegroundPresenter.shared
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// True when the user has denied notifications in System Settings.
    static func isDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings()
            .authorizationStatus == .denied
    }

    static func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Bypasses the enabled toggle on purpose — this is a plumbing test.
    static func postTest() {
        let content = UNMutableNotificationContent()
        content.title = "Test notification"
        content.body = "If you can read this, notifications work."
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    /// @AppStorage default is true, but UserDefaults.bool defaults false —
    /// treat "never set" as enabled to match the UI.
    private static var enabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "notifyOnStateChange") == nil
            ? true
            : defaults.bool(forKey: "notifyOnStateChange")
    }

    static func stateChanged(tunnel: Tunnel, from old: TunnelState, to new: TunnelState) {
        guard enabled else { return }
        let label = tunnel.environment.map { "\(tunnel.name) · \($0.rawValue)" } ?? tunnel.name

        if case .active = new, !old.isActive {
            post(title: "\(label) connected",
                 body: "\(tunnel.localPort) → \(tunnel.remoteHost):\(tunnel.remotePort)")
            return
        }
        if old.isActive, case .connecting = new {
            post(title: "\(label) dropped",
                 body: "Reconnecting…")
            return
        }
        if case .error(let message) = new {
            post(title: "\(label) failed", body: message)
        }
    }

    private static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
