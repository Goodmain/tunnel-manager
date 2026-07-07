import SwiftUI

/// The redesigned popover: bold header with live active count and bordered
/// icon buttons, tunnel rows with blinking connecting dots and colored
/// bordered actions, footer with profile context and Stop all.
struct MenuBarView: View {
    @EnvironmentObject private var controller: TunnelController
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismissPopover
    @State private var stopAllHovered = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            // A MenuBarExtra window self-sizes to its content and proposes no
            // concrete height, so ViewThatFits/ScrollView collapsed the list to
            // nothing. Render the list plainly when it's short; only switch to a
            // fixed-height ScrollView once there are enough rows to overflow.
            if controller.tunnels.count > 8 {
                ScrollView { tunnelList }
                    .frame(height: 420)
            } else {
                tunnelList
            }
            Divider()
            footer
        }
        .frame(width: 320)
    }

    private var activeCount: Int {
        controller.tunnels.filter { controller.state(of: $0).isActive }.count
    }

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Tunnel Manager")
                    .font(.system(size: 15, weight: .bold))
                Text("\(activeCount) of \(controller.tunnels.count) active")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                IconSquareButton(systemName: "gearshape", help: "Settings") {
                    showSettings()
                }
                IconSquareButton(systemName: "power", help: "Quit Tunnel Manager") {
                    // Quitting kills every active tunnel — confirm first when
                    // any are running so it's not a one-click surprise.
                    if controller.processes.isEmpty {
                        quit()
                    } else {
                        confirmQuit()
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    /// SwiftUI's confirmationDialog/alert do not fire their actions when hosted
    /// in a MenuBarExtra popover (the dialog shows but taps are dropped). Use a
    /// modal NSAlert, which works reliably from a menu-bar app.
    private func confirmQuit() {
        let count = controller.processes.count
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit Tunnel Manager?"
        alert.informativeText = "This stops \(count) active tunnel\(count == 1 ? "" : "s")."
        alert.addButton(withTitle: "Quit and stop \(count) tunnel\(count == 1 ? "" : "s")")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            quit()
        }
    }

    private func quit() {
        controller.stopAll()
        NSApplication.shared.terminate(nil)
    }

    private var tunnelList: some View {
        VStack(spacing: 3) {
            if let prompt = controller.mfaPrompt {
                MFAPromptCard(prompt: prompt)
            }
            if controller.tunnels.isEmpty {
                Text("No tunnels yet. Add one in Settings.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 20)
            }
            ForEach(controller.sortedTunnels) { tunnel in
                let state = controller.state(of: tunnel)
                let note = controller.awaitingCodeRotation.contains(tunnel.id)
                    ? "Waiting for a new MFA code…" : nil
                TunnelRow(tunnel: tunnel, state: state, note: note) {
                    if case .error = state {
                        controller.recover(tunnel)
                    } else {
                        controller.toggle(tunnel)
                    }
                }
            }
        }
        .padding(8)
    }

    private var footer: some View {
        HStack {
            if let profile = activeProfileSummary {
                Label(profile, systemImage: "person")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                controller.stopAll()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "stop")
                        .font(.system(size: 10, weight: .medium))
                    Text("Stop all")
                        .font(.system(size: 11.5))
                }
                .foregroundStyle(stopAllHovered ? .primary : .secondary)
                .frame(height: 26)
                .padding(.horizontal, 10)
                .background(
                    Color.primary.opacity(stopAllHovered ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.primary.opacity(stopAllHovered ? 0.3 : 0.18), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .disabled(controller.processes.isEmpty)
            .opacity(controller.processes.isEmpty ? 0.4 : 1)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.1)) {
                    stopAllHovered = hovering && !controller.processes.isEmpty
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var activeProfileSummary: String? {
        let profiles = Set(controller.tunnels.compactMap(\.profile))
        guard let first = profiles.first else { return nil }
        let region = AWSConfigReader.region(forProfile: first) ?? ""
        return profiles.count == 1 ? "\(first) · \(region)" : "\(profiles.count) profiles"
    }

    /// LSUIElement apps don't activate on openSettings(), and the window
    /// may already exist on another Space (click "does nothing") or get
    /// created behind other apps' windows (opens invisible). Retry until
    /// the window exists, pull it to the active Space, and order it front
    /// regardless of activation state.
    private func showSettings() {
        // Close the popover first — otherwise it floats above and steals
        // key status, forcing an extra click on the settings window.
        dismissPopover()
        openSettings()
        Task { @MainActor in
            for attempt in 0..<20 {
                if let window = NSApp.windows.first(where: {
                    $0.title.localizedCaseInsensitiveContains("settings")
                        || $0.identifier?.rawValue.contains("Settings") == true
                }) {
                    window.collectionBehavior.insert(.moveToActiveSpace)
                    if attempt == 0 || !window.isVisible { window.center() }
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

struct TunnelRow: View {
    let tunnel: Tunnel
    let state: TunnelState
    /// Optional connecting-phase note (e.g. waiting for a fresh MFA code).
    var note: String? = nil
    let onAction: () -> Void

    private var isConnecting: Bool { state == .connecting }

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(color: dotColor, blinking: isConnecting)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(tunnel.name)
                        .font(.system(size: 13, weight: .medium))
                    if let env = tunnel.environment {
                        EnvironmentBadge(env: env)
                    }
                }
                subtitleView
            }

            Spacer(minLength: 4)

            if case .active(let since) = state {
                Text(since, style: .relative)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.tunnelGreen)
            }

            ActionSquareButton(state: state, action: onAction)
        }
        .padding(8)
        .background(
            state.isActive ? Color.tunnelGreen.opacity(0.08) : .clear,
            in: RoundedRectangle(cornerRadius: 7)
        )
    }

    @ViewBuilder
    private var subtitleView: some View {
        if isConnecting, let note {
            Text(note)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.tunnelAmber)
                .lineLimit(1)
        } else {
            switch state {
            case .error(let message):
                Text(message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.tunnelRed)
                    .lineLimit(1)
            default:
                Text(verbatim: "\(tunnel.localPort) → :\(tunnel.remotePort)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var dotColor: Color {
        switch state {
        case .idle: .secondary.opacity(0.4)
        case .connecting: .tunnelAmber
        case .active: .tunnelGreen
        case .error: .tunnelRed
        }
    }
}

/// Small colored capsule: green dev, amber staging, red prod.
struct EnvironmentBadge: View {
    let env: DeployEnvironment

    var body: some View {
        Text(env.rawValue)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.15), in: Capsule())
    }

    private var color: Color {
        switch env {
        case .dev: .tunnelGreen
        case .staging: .tunnelAmber
        case .prod: .tunnelRed
        }
    }
}

/// Inline MFA code prompt shown at the top of the popover when a tunnel
/// start is paused on an MFA-gated profile.
struct MFAPromptCard: View {
    @EnvironmentObject private var controller: TunnelController
    let prompt: TunnelController.MFAPrompt
    @State private var code = ""
    @State private var fetching = false
    @FocusState private var focused: Bool
    @AppStorage("use1PasswordMFA") private var use1Password = false
    @AppStorage("onePasswordItem") private var onePasswordItem = ""

    private var onePasswordReady: Bool {
        use1Password && !onePasswordItem.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(.tint)
                Text("MFA code for \(prompt.profileName)")
                    .font(.system(size: 12.5, weight: .medium))
                Spacer()
                Button {
                    controller.cancelMFAPrompt()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text(prompt.mfaSerial.components(separatedBy: ":").last ?? "")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("123456", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .focused($focused)
                    .onSubmit(submit)
                    .onChange(of: code) { _, newValue in
                        // Digits only, six max; auto-submit on the sixth.
                        code = String(newValue.filter(\.isNumber).prefix(6))
                        if code.count == 6 { submit() }
                    }
                if onePasswordReady {
                    Button {
                        fetchFromOnePassword()
                    } label: {
                        if fetching {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "key.fill")
                        }
                    }
                    .help("Fill from 1Password")
                    .disabled(fetching)
                }
                Button("Start", action: submit)
                    .disabled(code.count != 6)
            }

            if let error = controller.mfaErrorMessage {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.tunnelRed)
            }
        }
        .padding(10)
        .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.tint.opacity(0.35), lineWidth: 0.5))
        .onAppear { focused = true }
    }

    private func fetchFromOnePassword() {
        guard !fetching else { return }
        fetching = true
        Task { @MainActor in
            defer { fetching = false }
            do {
                let otp = try await OnePasswordService.fetchOTP(itemReference: onePasswordItem)
                code = otp   // onChange auto-submits at six digits
            } catch {
                controller.mfaErrorMessage = error.localizedDescription
            }
        }
    }

    private func submit() {
        guard code.count == 6 else { return }
        controller.submitMFACode(code)
    }
}
