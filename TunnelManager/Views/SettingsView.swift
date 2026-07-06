import SwiftUI
import UserNotifications
import ServiceManagement
import UniformTypeIdentifiers

struct SettingsView: View {
    enum Section: String, CaseIterable, Identifiable {
        case general = "General"
        case tunnels = "Tunnels"
        case aws = "AWS"
        case info = "Info"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .general: "gearshape"
            case .tunnels: "arrow.left.arrow.right"
            case .aws: "cloud"
            case .info: "info.circle"
            }
        }
    }

    @State private var selection: Section = .general

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        // Resizable rather than pinned: the tunnel editor and long profile
        // lists overflow a fixed box. Give a sensible default and floors.
        .frame(minWidth: 720, idealWidth: 860, maxWidth: .infinity,
               minHeight: 520, idealHeight: 620, maxHeight: .infinity)
    }

    /// Custom sidebar — NavigationSplitView inside a Settings scene adds a
    /// collapse toolbar and renders glitchy; a plain column with a selection
    /// pill matches the reference and never misbehaves.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Section.allCases) { section in
                Button {
                    selection = section
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: section.icon)
                            .font(.system(size: 13))
                            .frame(width: 18)
                        Text(section.rawValue)
                            .font(.system(size: 13, weight: selection == section ? .medium : .regular))
                    }
                    .padding(.vertical, 7)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        selection == section ? Color.accentColor : .clear,
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .foregroundStyle(selection == section ? .white : .primary)
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 175)
        .background(.background.secondary)
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .general: GeneralTab()
        case .tunnels: TunnelsTab()
        case .aws: AWSTab()
        case .info: InfoTab()
        }
    }
}

/// Row with title + muted description on the left, control trailing —
/// the grouped-settings pattern from the approved mockups.
struct SettingRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            control
        }
    }
}

/// Filled rounded text field, backed by NSTextField — SwiftUI's plain
/// TextField wraps/clips long values inside Form rows. Single line always:
/// long text scrolls horizontally while editing, never spills the pill.
struct FilledTextField: View {
    let placeholder: String
    @Binding var text: String
    var width: CGFloat = 200
    var monospaced = false

    var body: some View {
        FilledNSTextField(text: $text, placeholder: placeholder, monospaced: monospaced)
            .frame(height: 17)
            .padding(.vertical, 6)
            .padding(.horizontal, 11)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .frame(width: width)
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct FilledNSTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let monospaced: Bool

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = monospaced
            ? .monospacedSystemFont(ofSize: 12, weight: .regular)
            : .systemFont(ofSize: 12.5)
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        if field.currentEditor() == nil, field.stringValue != text {
            field.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

// MARK: - Tunnels

struct TunnelsTab: View {
    @EnvironmentObject private var controller: TunnelController
    @AppStorage("defaultAWSProfile") private var defaultAWSProfile = ""
    @State private var editing: Tunnel?
    @State private var editingIsNew = false
    @State private var pendingDelete: Tunnel?

    var body: some View {
        if let tunnel = editing {
            TunnelEditorView(tunnel: tunnel, isNew: editingIsNew) { saved in
                controller.upsert(saved)
                editing = nil
            } onCancel: {
                editing = nil
            }
        } else {
            list
        }
    }

    private var list: some View {
        Form {
            Section {
                ForEach(controller.sortedTunnels) { tunnel in
                    TunnelListRow(
                        tunnel: tunnel,
                        onEdit: { editingIsNew = false; editing = tunnel },
                        onDelete: { pendingDelete = tunnel }
                    )
                }
                if controller.tunnels.isEmpty {
                    Text("No tunnels yet.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("Saved tunnels")
                    Spacer()
                    Button {
                        editingIsNew = true
                        // Ports start unset (0 = empty field) — prefilled
                        // defaults invite duplicate local ports.
                        editing = Tunnel(
                            name: "", remoteHost: "", remotePort: 0, localPort: 0,
                            transport: .ecsExec(cluster: "", service: nil),
                            profile: defaultAWSProfile.isEmpty ? nil : defaultAWSProfile
                        )
                    } label: {
                        Label("Add tunnel", systemImage: "plus")
                    }
                    .textCase(nil)
                }
            } footer: {
                Text("Tunnels are ordered A–Z everywhere.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Tunnels")
        .confirmationDialog(
            "Delete tunnel?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { tunnel in
            Button("Delete", role: .destructive) {
                controller.delete(tunnel)
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { tunnel in
            Text("""
            Name: \(tunnel.name)
            \(tunnel.localPort) → \(tunnel.remoteHost):\(tunnel.remotePort)
            An active session will be stopped. This can't be undone.
            """)
        }
    }
}

/// Row with hover-revealed edit/delete actions.
struct TunnelListRow: View {
    let tunnel: Tunnel
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(tunnel.name).font(.system(size: 13, weight: .medium))
                    if let env = tunnel.environment {
                        EnvironmentBadge(env: env)
                    }
                }
                Text(tunnel.subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if hovered {
                HStack(spacing: 6) {
                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.primary.opacity(0.18), lineWidth: 1))
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("Edit")
                    Button(action: onDelete) {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.tunnelRed)
                            .frame(width: 24, height: 24)
                            .background(Color.tunnelRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.tunnelRed.opacity(0.4), lineWidth: 1))
                            .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("Delete")
                }
                .transition(.opacity)
            } else {
                Text(tunnel.transport.displayName)
                    .font(.system(size: 10.5))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.tint.opacity(0.12), in: Capsule())
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(
            hovered ? Color.primary.opacity(0.05) : .clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(alignment: .leading) {
            if hovered {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.accentColor)
                    .frame(width: 2)
                    .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, -8)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) { hovered = hovering }
        }
    }
}

// MARK: - Tunnel editor (full-width, settings grammar, staged connection test)

struct TunnelEditorView: View {
    @EnvironmentObject private var controller: TunnelController
    @State var tunnel: Tunnel
    let isNew: Bool
    let onSave: (Tunnel) -> Void
    let onCancel: () -> Void

    private enum Mode: String, CaseIterable {
        case ssm = "SSM bastion"
        case ecs = "ECS task"
        case eic = "EIC endpoint"
        case ssh = "SSH"
    }

    @State private var mode: Mode
    @State private var bastionId = ""
    @State private var ecsCluster = ""
    @State private var ecsService = ""
    @State private var endpointId = ""
    @State private var jumpHost = ""
    @State private var identityFile = ""
    @State private var overridingRegion = false
    @State private var mfaTestCode = ""
    @StateObject private var tester = ConnectionTester()
    private let profiles = AWSConfigReader.profiles()

    init(tunnel: Tunnel, isNew: Bool, onSave: @escaping (Tunnel) -> Void, onCancel: @escaping () -> Void) {
        _tunnel = State(initialValue: tunnel)
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
        switch tunnel.transport {
        case .ssmBastion(let id):
            _mode = State(initialValue: .ssm)
            _bastionId = State(initialValue: id)
        case .ecsExec(let cluster, let service):
            _mode = State(initialValue: .ecs)
            _ecsCluster = State(initialValue: cluster)
            _ecsService = State(initialValue: service ?? "")
        case .eicEndpoint(let id):
            _mode = State(initialValue: .eic)
            _endpointId = State(initialValue: id ?? "")
        case .ssh(let host, let identity):
            _mode = State(initialValue: .ssh)
            _jumpHost = State(initialValue: host)
            _identityFile = State(initialValue: identity ?? "")
        }
        _overridingRegion = State(initialValue: tunnel.regionOverride != nil)

        // The profile picker shows the first profile as a fallback when the
        // model is nil, but the model stayed nil unless the user actively
        // changed the selection — so a new AWS tunnel could save profile:nil
        // (and hit the spurious "no region" branch). Seed the model to match
        // what the picker displays. SSH tunnels ignore the profile entirely.
        if _mode.wrappedValue != .ssh, _tunnel.wrappedValue.profile == nil {
            _tunnel.wrappedValue.profile = profiles.first?.name
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                Section("Tunnel") {
                    SettingRow(title: "Name") {
                        FilledTextField(placeholder: "my-tunnel", text: $tunnel.name, width: 240)
                    }
                    SettingRow(title: "Environment") {
                        Picker("", selection: $tunnel.environment) {
                            Text("None").tag(DeployEnvironment?.none)
                            ForEach(DeployEnvironment.allCases) { env in
                                Text(env.rawValue.capitalized).tag(Optional(env))
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 300)
                    }
                }

                Section("Endpoint") {
                    SettingRow(title: "Remote host") {
                        FilledTextField(placeholder: "db.example.internal", text: $tunnel.remoteHost,
                                        width: 420, monospaced: true)
                    }
                    SettingRow(title: "Ports") {
                        HStack(spacing: 8) {
                            Text("remote").font(.system(size: 11)).foregroundStyle(.secondary)
                            PortField(value: $tunnel.remotePort)
                            Image(systemName: "arrow.left")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                            Text("local").font(.system(size: 11)).foregroundStyle(.secondary)
                            PortField(value: $tunnel.localPort)
                        }
                    }
                }

                Section("Connection") {
                    Picker("", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    switch mode {
                    case .ssm:
                        SettingRow(title: "Bastion (SSM target)") {
                            FilledTextField(placeholder: "i-0123456789abcdef", text: $bastionId,
                                            width: 240, monospaced: true)
                        }
                    case .ecs:
                        SettingRow(title: "ECS cluster") {
                            FilledTextField(placeholder: "cluster-name", text: $ecsCluster,
                                            width: 240, monospaced: true)
                        }
                        SettingRow(title: "Service",
                                   subtitle: "Optional — narrows which task is picked.") {
                            FilledTextField(placeholder: "any", text: $ecsService,
                                            width: 240, monospaced: true)
                        }
                        Text("Target task is resolved at start — survives deploys.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    case .eic:
                        SettingRow(title: "Instance Connect Endpoint",
                                   subtitle: "Leave empty to auto-detect in the VPC.") {
                            FilledTextField(placeholder: "eice-…", text: $endpointId,
                                            width: 240, monospaced: true)
                        }
                    case .ssh:
                        SettingRow(title: "Jump host") {
                            FilledTextField(placeholder: "user@host", text: $jumpHost,
                                            width: 240, monospaced: true)
                        }
                        SettingRow(title: "Identity file") {
                            FilledTextField(placeholder: "~/.ssh/key.pem", text: $identityFile,
                                            width: 240, monospaced: true)
                        }
                    }
                }

                if mode != .ssh {
                    Section("AWS") {
                        SettingRow(title: "AWS profile") {
                            Picker("", selection: profileBinding) {
                                ForEach(profiles) { Text($0.name).tag($0.name) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        if let warning = profileWarning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 11)).foregroundStyle(Color.tunnelAmber)
                        }
                        // Branch structure is decided ONLY by profileHasRegion and
                        // the explicit Override button — never by typing/selection,
                        // which previously swapped the field out from under the user.
                        if profileHasRegion {
                            if overridingRegion {
                                SettingRow(title: "Region override") {
                                    HStack(spacing: 8) {
                                        regionPicker
                                        Button("Use profile default") {
                                            overridingRegion = false
                                            tunnel.regionOverride = nil
                                        }
                                        .controlSize(.small)
                                    }
                                }
                            } else {
                                SettingRow(title: "Region",
                                           subtitle: "\(inheritedRegion) · from profile") {
                                    Button("Override") {
                                        tunnel.regionOverride = inheritedRegion
                                        overridingRegion = true
                                    }
                                    .controlSize(.small)
                                }
                            }
                        } else {
                            SettingRow(title: "Region",
                                       subtitle: "Profile has no region — required here.") {
                                regionPicker
                            }
                        }
                    }
                }

                Section("Options") {
                    SettingRow(title: "Reconnect automatically",
                               subtitle: "Restart the session if it drops.") {
                        Toggle("", isOn: $tunnel.autoReconnect).labelsHidden().toggleStyle(.switch)
                    }
                    SettingRow(title: "Favorite",
                               subtitle: "Started automatically on launch.") {
                        Toggle("", isOn: $tunnel.favorite).labelsHidden().toggleStyle(.switch)
                    }
                }

                if tester.hasRun {
                    Section("Connection test") {
                        ForEach(ConnectionTester.Stage.allCases) { stage in
                            testStageRow(stage)
                        }
                        if tester.needsMFA {
                            SettingRow(title: "MFA code") {
                                HStack(spacing: 8) {
                                    FilledTextField(placeholder: "123456", text: $mfaTestCode,
                                                    width: 100, monospaced: true)
                                    Button("Sign in & retest") { signInAndRetest() }
                                        .disabled(mfaTestCode.count != 6)
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            footerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                onCancel()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                    Text("Back").font(.system(size: 12.5))
                }
                .foregroundStyle(.secondary)
                .padding(.vertical, 5).padding(.horizontal, 9)
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.primary.opacity(0.18), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            Text(isNew ? "New tunnel" : "Edit tunnel").font(.headline)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var footerBar: some View {
        HStack {
            if let reason = saveBlockedReason {
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.tunnelAmber)
            }
            Spacer()
            Button(tester.running ? "Testing…" : "Test connection") { runTest() }
                .disabled(tester.running || saveBlockedReason != nil)
            Button("Cancel") { onCancel() }
            Button("Save tunnel") { onSave(draftTunnel) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saveBlockedReason != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.background.secondary)
    }

    @ViewBuilder
    private func testStageRow(_ stage: ConnectionTester.Stage) -> some View {
        let state = tester.states[stage] ?? .pending
        HStack(spacing: 8) {
            switch state {
            case .pending:
                Image(systemName: "circle.dotted")
                    .font(.system(size: 13)).foregroundStyle(.tertiary)
            case .running:
                ProgressView().controlSize(.small)
            case .ok:
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 13)).foregroundStyle(Color.tunnelGreen)
            case .failed:
                Image(systemName: "xmark.circle")
                    .font(.system(size: 13)).foregroundStyle(Color.tunnelRed)
            }
            Text(stage.rawValue).font(.system(size: 12.5))
            Spacer()
            switch state {
            case .ok(let detail):
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            case .failed(let message):
                Text(message).font(.system(size: 11)).foregroundStyle(Color.tunnelRed)
                    .lineLimit(2).multilineTextAlignment(.trailing)
            default:
                EmptyView()
            }
        }
    }

    // MARK: - Test actions

    /// The tunnel as it would be saved right now.
    private var draftTunnel: Tunnel {
        var draft = tunnel
        draft.transport = builtTransport
        if !overridingRegion && profileHasRegion { draft.regionOverride = nil }
        return draft
    }

    private func runTest() {
        Task { @MainActor in
            await tester.run(
                tunnel: draftTunnel,
                mfa: controller.mfa,
                awsPath: controller.dependencies.awsPath ?? "/usr/local/bin/aws"
            )
        }
    }

    private func signInAndRetest() {
        guard let profileName = tunnel.profile else { return }
        let code = mfaTestCode
        mfaTestCode = ""
        Task { @MainActor in
            do {
                _ = try await controller.mfa.assumeRole(
                    profileName: profileName,
                    code: code,
                    awsPath: controller.dependencies.awsPath ?? "/usr/local/bin/aws",
                    region: tunnel.regionOverride
                )
                await tester.run(
                    tunnel: draftTunnel,
                    mfa: controller.mfa,
                    awsPath: controller.dependencies.awsPath ?? "/usr/local/bin/aws"
                )
            } catch {
                tester.states[.credentials] = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Validation (unchanged behavior)

    private var builtTransport: Transport {
        let trim = { (s: String) in s.trimmingCharacters(in: .whitespaces) }
        return switch mode {
        case .ssm: .ssmBastion(instanceId: trim(bastionId))
        case .ecs: .ecsExec(cluster: trim(ecsCluster), service: trim(ecsService).isEmpty ? nil : trim(ecsService))
        case .eic: .eicEndpoint(endpointId: trim(endpointId).isEmpty ? nil : trim(endpointId))
        case .ssh: .ssh(jumpHost: trim(jumpHost), identityFile: trim(identityFile).isEmpty ? nil : trim(identityFile))
        }
    }

    private var inheritedRegion: String {
        guard let profile = tunnel.profile else { return "—" }
        return AWSConfigReader.region(forProfile: profile) ?? "—"
    }

    private var profileHasRegion: Bool {
        guard let profile = tunnel.profile else { return false }
        return AWSConfigReader.region(forProfile: profile) != nil
    }

    private var regionResolvable: Bool {
        mode == .ssh || profileHasRegion || tunnel.regionOverride != nil
    }

    private var transportFieldsValid: Bool {
        switch mode {
        case .ssm: !bastionId.trimmingCharacters(in: .whitespaces).isEmpty
        case .ecs: !ecsCluster.trimmingCharacters(in: .whitespaces).isEmpty
        case .eic: true
        case .ssh: !jumpHost.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private var saveBlockedReason: String? {
        if tunnel.name.isEmpty { return "Set a name" }
        if tunnel.remoteHost.isEmpty { return "Set the remote host" }
        if !(1...65535).contains(tunnel.remotePort) { return "Set the remote port" }
        if !(1...65535).contains(tunnel.localPort) { return "Set the local port" }
        if let clash = controller.tunnels.first(where: {
            $0.id != tunnel.id && $0.localPort == tunnel.localPort
        }) {
            return "Local port \(tunnel.localPort) is already used by \(clash.name)"
        }
        if controller.tunnels.contains(where: {
            $0.id != tunnel.id
                && $0.name.trimmingCharacters(in: .whitespaces).lowercased()
                    == tunnel.name.trimmingCharacters(in: .whitespaces).lowercased()
                && $0.environment == tunnel.environment
        }) {
            let env = tunnel.environment.map { " (\($0.rawValue))" } ?? ""
            return "A tunnel named \(tunnel.name)\(env) already exists"
        }
        if !transportFieldsValid {
            return switch mode {
            case .ssm: "Set the bastion instance ID"
            case .ecs: "Set the ECS cluster"
            case .ssh: "Set the jump host"
            case .eic: nil
            }
        }
        if !regionResolvable { return "Set a region" }
        return nil
    }

    private var profileWarning: String? {
        guard let name = tunnel.profile,
              let profile = AWSConfigReader.profile(named: name),
              profile.roleArn != nil,
              AWSConfigReader.effectiveMFASerial(forProfile: name) == nil else { return nil }
        return "Profile assumes a role without mfa_serial — add it to this profile or its source profile in ~/.aws/config"
    }

    private var profileBinding: Binding<String> {
        Binding(
            get: { tunnel.profile ?? profiles.first?.name ?? "default" },
            set: { tunnel.profile = $0 }
        )
    }

    private var regionBinding: Binding<String> {
        Binding(
            get: { tunnel.regionOverride ?? "" },
            set: { tunnel.regionOverride = $0.isEmpty ? nil : $0 }
        )
    }

    /// Region as a picker over the known region set — no typos, no
    /// focus-stealing, and "Not set" is an explicit state.
    private var regionPicker: some View {
        Picker("", selection: regionBinding) {
            Text("Not set").tag("")
            ForEach(AWSRegions.all, id: \.self) { region in
                Text(region).tag(region)
            }
        }
        .labelsHidden()
        .fixedSize()
    }
}

/// Small round bordered stepper button (− / +) per the reference design.
struct StepButton: View {
    let systemName: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovered ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(
                    Color.primary.opacity(hovered ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 13)
                )
                .overlay(RoundedRectangle(cornerRadius: 13)
                    .stroke(Color.primary.opacity(hovered ? 0.3 : 0.18), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 13))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) { hovered = hovering }
        }
    }
}

/// Small filled numeric field for ports, backed by NSTextField —
/// SwiftUI's plain TextField misaligns its baseline inside Form rows.
struct PortField: View {
    @Binding var value: Int

    var body: some View {
        PortNSTextField(value: $value)
            .frame(width: 52, height: 17)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct PortNSTextField: NSViewRepresentable {
    @Binding var value: Int

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.alignment = .center
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = false
        field.placeholderString = "port"
        field.delegate = context.coordinator
        field.stringValue = value == 0 ? "" : String(value)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        // Don't clobber in-progress edits. 0 means unset → empty field.
        let desired = value == 0 ? "" : String(value)
        if field.currentEditor() == nil, field.stringValue != desired {
            field.stringValue = desired
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let value: Binding<Int>
        init(value: Binding<Int>) { self.value = value }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let digits = String(field.stringValue.filter(\.isNumber).prefix(5))
            if digits != field.stringValue { field.stringValue = digits }
            value.wrappedValue = Int(digits) ?? 0
        }
    }
}

// MARK: - AWS

struct AWSTab: View {
    @EnvironmentObject private var controller: TunnelController
    @State private var profiles = AWSConfigReader.profiles()

    @AppStorage("defaultAWSProfile") private var defaultAWSProfile = ""

    var body: some View {
        Form {
            Section("Profile") {
                SettingRow(title: "Default AWS profile",
                           subtitle: "Used for new connections and quick actions.") {
                    Picker("", selection: $defaultAWSProfile) {
                        Text("None").tag("")
                        ForEach(profiles) { Text($0.name).tag($0.name) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingRow(title: "Config file",
                           subtitle: "~/.aws/config · \(profiles.count) profiles found") {
                    EmptyView()
                }
            }

            Section("Session") {
                if sessionEntries.isEmpty {
                    Text("No sessions yet — one starts when a tunnel needs MFA.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                ForEach(sessionEntries, id: \.name) { entry in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name).font(.system(size: 13, weight: .semibold))
                            if let auth = entry.authLine {
                                Text(auth)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if let mfaLine = entry.mfaLine {
                                HStack(spacing: 4) {
                                    Image(systemName: "lock.shield")
                                        .font(.system(size: 10)).foregroundStyle(.tint)
                                    Text(mfaLine)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(entry.detail)
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(entry.active ? Color.tunnelGreen : Color.tunnelAmber)
                                .padding(.top, 1)
                        }
                        Spacer()
                        HStack(spacing: 5) {
                            Circle()
                                .fill(entry.active ? Color.tunnelGreen : Color.tunnelAmber)
                                .frame(width: 6, height: 6)
                            Text(entry.active ? "Active" : "Expired")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(entry.active ? Color.tunnelGreen : Color.tunnelAmber)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(
                            (entry.active ? Color.tunnelGreen : Color.tunnelAmber).opacity(0.12),
                            in: Capsule()
                        )
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("Dependencies") {
                ForEach(controller.dependencies.dependencies) { dep in
                    dependencyRow(dep)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("AWS")
        .onAppear { profiles = AWSConfigReader.profiles() }
    }

    private struct SessionEntry {
        let name: String
        let authLine: String?
        let mfaLine: String?
        let detail: String
        let active: Bool
    }

    private var sessionEntries: [SessionEntry] {
        controller.mfa.cache
            .map { name, creds in
                let profile = AWSConfigReader.profile(named: name)
                // Priority: region the session was actually created with,
                // then the profile chain — never "no region" for a session
                // that is demonstrably talking to one.
                let region = creds.region ?? AWSConfigReader.effectiveRegion(forProfile: name)
                let auth = profile.map { authLine($0, region: region) }
                let mfa = AWSConfigReader.effectiveMFASerial(forProfile: name)
                    .map { mfaLine(serial: $0, ownSerial: profile?.mfaSerial) }

                let seconds = Int(creds.expiration.timeIntervalSinceNow)
                if seconds > 0 {
                    return SessionEntry(
                        name: name, authLine: auth, mfaLine: mfa,
                        detail: "Session expires in \(seconds / 3600)h \((seconds % 3600) / 60)m",
                        active: true
                    )
                }
                let ago = -seconds
                let agoText = ago >= 3600 ? "\(ago / 3600)h ago" : "\(max(ago / 60, 1))m ago"
                return SessionEntry(name: name, authLine: auth, mfaLine: mfa,
                                    detail: "Session expired \(agoText)", active: false)
            }
            .sorted { $0.name < $1.name }
    }

    // MARK: Profiles

    private func authLine(_ profile: AWSProfile, region resolved: String? = nil) -> String {
        let region = resolved ?? profile.region ?? "no region"
        if profile.isSSO { return "SSO · \(region)" }
        if let roleArn = profile.roleArn {
            let role = roleArn.components(separatedBy: "/").last ?? roleArn
            return "IAM · role \(role) · \(region)"
        }
        return "Keys · \(region)"
    }

    private func mfaLine(serial: String, ownSerial: String?) -> String {
        let short = serial.components(separatedBy: ":").last ?? serial
        return ownSerial == nil ? "\(short) (inherited from default)" : short
    }

    // MARK: Dependencies

    @ViewBuilder
    private func dependencyRow(_ dep: DependencyChecker.Dependency) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(dep.displayName).font(.system(size: 13, weight: .semibold))
                    Text(dependencySubtitle(dep))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                switch dep.status {
                case .checking, .installing:
                    if dep.status == .installing {
                        Text("Installing…").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    ProgressView().controlSize(.small)
                case .ok:
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.tunnelGreen)
                case .missing:
                    Button("Install") { controller.dependencies.install(dep.id) }
                        .controlSize(.small)
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.tunnelAmber)
                case .failed:
                    Button("Retry") { controller.dependencies.install(dep.id) }
                        .controlSize(.small)
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.tunnelAmber)
                }
            }
            if case .failed(let message) = dep.status {
                Text(message)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.tunnelRed)
                Text(dep.brewCommandText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }

    private func dependencySubtitle(_ dep: DependencyChecker.Dependency) -> String {
        if let path = dep.path {
            return dep.version.map { "\(path) · \($0)" } ?? path
        }
        return "not found on PATH"
    }
}

// MARK: - General

struct GeneralTab: View {
    @EnvironmentObject private var controller: TunnelController
    @AppStorage("startFavoritesOnLaunch") private var startFavoritesOnLaunch = false
    @AppStorage("notifyOnStateChange") private var notifyOnStateChange = true
    @AppStorage("mfaSessionHours") private var mfaSessionHours = 8
    @AppStorage("reconnectMaxAttempts") private var reconnectMaxAttempts = 5
    @AppStorage("reconnectDelaySeconds") private var reconnectDelaySeconds = 5
    @AppStorage("appTheme") private var appTheme = AppTheme.system.rawValue
    @AppStorage("use1PasswordMFA") private var use1Password = false
    @AppStorage("onePasswordItem") private var onePasswordItem = ""
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var showImporter = false
    @State private var showExporter = false
    @State private var ioError: String?
    @State private var opTesting = false
    @State private var opTestResult: (ok: Bool, message: String)?
    @State private var notificationsDenied = false
    @State private var notifStatusText = "Checking permission…"

    var body: some View {
        Form {
            Section("Appearance") {
                SettingRow(title: "Theme",
                           subtitle: "Follow the system, or force light or dark.") {
                    Picker("", selection: $appTheme) {
                        ForEach(AppTheme.allCases) { theme in
                            Text(theme.label).tag(theme.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 220)
                    .onChange(of: appTheme) { _, newValue in
                        (AppTheme(rawValue: newValue) ?? .system).apply()
                    }
                }
            }

            Section("Startup") {
                SettingRow(title: "Launch at login",
                           subtitle: "Tunnel Manager starts when you sign in to your Mac.") {
                    Toggle("", isOn: $launchAtLogin).labelsHidden().toggleStyle(.switch)
                        .onChange(of: launchAtLogin) { _, enabled in
                            try? enabled
                                ? SMAppService.mainApp.register()
                                : SMAppService.mainApp.unregister()
                        }
                }
                SettingRow(title: "Start favorite tunnels on launch",
                           subtitle: "Tunnels marked as favorite connect automatically.") {
                    Toggle("", isOn: $startFavoritesOnLaunch).labelsHidden().toggleStyle(.switch)
                }
            }

            Section("Notifications") {
                SettingRow(title: "Tunnel connected or dropped",
                           subtitle: "Notify when a tunnel changes state or fails.") {
                    Toggle("", isOn: $notifyOnStateChange).labelsHidden().toggleStyle(.switch)
                }
                SettingRow(title: "Send test notification",
                           subtitle: notifStatusText) {
                    Button("Send test") { TunnelNotifier.postTest() }
                        .controlSize(.small)
                }
                if notificationsDenied {
                    Label("Notifications are disabled for Tunnel Manager in System Settings → Notifications.",
                          systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11)).foregroundStyle(Color.tunnelAmber)
                }
            }

            Section("Reconnection") {
                SettingRow(title: "Reconnect delay",
                           subtitle: "Wait before each retry.") {
                    HStack(spacing: 10) {
                        Slider(value: Binding(
                            get: { Double(reconnectDelaySeconds) },
                            set: { reconnectDelaySeconds = Int($0) }
                        ), in: 1...30, step: 1)
                        .frame(width: 360)
                        Text("\(reconnectDelaySeconds)s")
                            .font(.system(size: 12.5, weight: .semibold))
                            .monospacedDigit()
                            .frame(width: 32, alignment: .trailing)
                    }
                }
                SettingRow(title: "Max reconnect attempts",
                           subtitle: "How many times a dropped tunnel is retried before giving up.") {
                    HStack(spacing: 10) {
                        StepButton(systemName: "minus") {
                            reconnectMaxAttempts = max(1, reconnectMaxAttempts - 1)
                        }
                        Text("\(reconnectMaxAttempts)")
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                            .frame(width: 26)
                        StepButton(systemName: "plus") {
                            reconnectMaxAttempts = min(20, reconnectMaxAttempts + 1)
                        }
                    }
                }
            }

            Section("AWS sessions") {
                SettingRow(title: "MFA session duration",
                           subtitle: "Must not exceed the role's MaxSessionDuration or sign-in fails.") {
                    Picker("", selection: $mfaSessionHours) {
                        Text("1 hour").tag(1)
                        Text("2 hours").tag(2)
                        Text("4 hours").tag(4)
                        Text("8 hours").tag(8)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }

            Section("1Password") {
                SettingRow(title: "Fill MFA codes from 1Password",
                           subtitle: "Codes are fetched on demand — the secret never leaves 1Password.") {
                    Toggle("", isOn: $use1Password).labelsHidden().toggleStyle(.switch)
                }
                if use1Password {
                    SettingRow(title: "Item name",
                               subtitle: "The entry's title in 1Password holding your AWS one-time password. Use op://Vault/Item to disambiguate.") {
                        HStack(spacing: 8) {
                            FilledTextField(placeholder: "AWS", text: $onePasswordItem)
                            Button(opTesting ? "Testing…" : "Test") { testOnePassword() }
                                .disabled(opTesting || onePasswordItem.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    if let result = opTestResult {
                        Label(result.message, systemImage: result.ok ? "checkmark.circle" : "xmark.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(result.ok ? Color.tunnelGreen : Color.tunnelRed)
                    }
                    if OnePasswordService.opPath() == nil {
                        Label("1Password CLI not found — install it from the AWS tab's dependencies.",
                              systemImage: "exclamationmark.triangle")
                            .font(.system(size: 11)).foregroundStyle(Color.tunnelAmber)
                    } else {
                        Text("Find the item from Terminal: op item list | grep -i aws, then verify: op item get \"AWS\" --otp. Requires \"Integrate with 1Password CLI\" in 1Password → Settings → Developer.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Configuration") {
                SettingRow(title: "Tunnel definitions",
                           subtitle: "Share with the team. No credentials are included.") {
                    HStack(spacing: 8) {
                        Button("Export tunnels.json") { showExporter = true }
                        Button("Import") { showImporter = true }
                    }
                }
                SettingRow(title: "Logs",
                           subtitle: "Per-tunnel logs of every launch, error, and reconnect.") {
                    Button("Reveal in Finder") {
                        let dir = FileManager.default
                            .urls(for: .libraryDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("Logs/TunnelManager", isDirectory: true)
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .task {
            let status = await TunnelNotifier.authorizationStatus()
            notificationsDenied = status == .denied
            notifStatusText = switch status {
            case .authorized: "Permission granted."
            case .denied: "Permission denied in System Settings."
            case .notDetermined: "Permission not requested yet."
            case .provisional, .ephemeral: "Provisional permission."
            @unknown default: "Unknown permission state."
            }
        }
        .fileExporter(
            isPresented: $showExporter,
            document: TunnelsDocument(data: (try? controller.exportData()) ?? Data()),
            contentType: .json,
            defaultFilename: "tunnels"
        ) { result in
            if case .failure(let error) = result {
                ioError = "Export failed: \(error.localizedDescription)"
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
            // Surface every failure instead of silently doing nothing — a bad
            // or unreadable file previously looked like a no-op to the user.
            switch result {
            case .failure(let error):
                ioError = "Import failed: \(error.localizedDescription)"
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try controller.importData(try Data(contentsOf: url))
                } catch {
                    ioError = "Import failed: \(error.localizedDescription)"
                }
            }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { ioError != nil },
            set: { if !$0 { ioError = nil } }
        )) {
            Button("OK", role: .cancel) { ioError = nil }
        } message: {
            Text(ioError ?? "")
        }
    }

    private func testOnePassword() {
        opTesting = true
        opTestResult = nil
        Task { @MainActor in
            defer { opTesting = false }
            do {
                _ = try await OnePasswordService.fetchOTP(itemReference: onePasswordItem)
                opTestResult = (true, "Works — received a one-time code")
            } catch {
                opTestResult = (false, error.localizedDescription)
            }
        }
    }
}

struct TunnelsDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - Info

struct InfoTab: View {
    private let githubURL = URL(string: "https://github.com/Goodmain/tunnel-manager")!
    private let changelogURL = URL(string: "https://github.com/Goodmain/tunnel-manager/blob/main/CHANGELOG.md")!
    private let issuesURL = URL(string: "https://github.com/Goodmain/tunnel-manager/issues")!

    @StateObject private var updates = UpdateChecker()

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }
    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 96, height: 96)
                    .padding(.top, 24)

                VStack(spacing: 3) {
                    Text("Tunnel Manager")
                        .font(.system(size: 21, weight: .bold))
                    Text("Version \(version) (build \(build))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Text("macOS menu bar app for managing port-forwarding tunnels\nvia SSM bastions, ECS Exec, EC2 Instance Connect, and SSH.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 10) {
                    infoLink("GitHub", icon: "chevron.left.forwardslash.chevron.right", url: githubURL)
                    infoLink("Changelog", icon: "doc.text", url: changelogURL)
                    infoLink("Report Issue", icon: "ant", url: issuesURL)
                }
                .padding(.top, 4)
            }

            Form {
                Section {
                    SettingRow(title: "Updates", subtitle: updateSubtitle) {
                        updateControl
                    }
                    SettingRow(title: "License", subtitle: "MIT © 2026") {
                        EmptyView()
                    }
                }
            }
            .formStyle(.grouped)
        }
        .navigationTitle("Info")
        .task { await updates.check() }
    }

    private var updateSubtitle: String {
        switch updates.status {
        case .idle, .checking: "Checking GitHub releases…"
        case .upToDate: "You're on the latest version."
        case .available(let v, _): "Version \(v) is available — you have \(updates.currentVersion)."
        case .failed(let message): message
        }
    }

    @ViewBuilder
    private var updateControl: some View {
        switch updates.status {
        case .checking:
            ProgressView().controlSize(.small)
        case .available(_, let url):
            HStack(spacing: 8) {
                Button("View release") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Copy brew command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("brew upgrade --cask tunnel-manager", forType: .string)
                }
                .controlSize(.small)
            }
        case .upToDate:
            Label("Up to date", systemImage: "checkmark.circle")
                .font(.system(size: 11.5))
                .foregroundStyle(Color.tunnelGreen)
        default:
            Button("Check now") { Task { await updates.check() } }
                .controlSize(.small)
        }
    }

    private func infoLink(_ title: String, icon: String, url: URL) -> some View {
        InfoLinkButton(title: title, icon: icon, url: url)
    }
}

/// Bordered link that reads as clickable: accent text, hover lift,
/// pointing-hand cursor.
struct InfoLinkButton: View {
    let title: String
    let icon: String
    let url: URL
    @State private var hovered = false

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10.5))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(Color.accentColor)
            .padding(.vertical, 5).padding(.horizontal, 11)
            .background(
                Color.accentColor.opacity(hovered ? 0.1 : 0),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(RoundedRectangle(cornerRadius: 7)
                .stroke(Color.accentColor.opacity(hovered ? 0.55 : 0.35), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .onHover { hovering in
            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            withAnimation(.easeInOut(duration: 0.1)) { hovered = hovering }
        }
    }
}
