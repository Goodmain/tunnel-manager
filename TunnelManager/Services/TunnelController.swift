import Foundation
import Combine
import AppKit

/// Single source of truth: saved tunnels, running processes, and the
/// derived aggregate status that drives the menu bar icon.
@MainActor
final class TunnelController: ObservableObject {
    @Published var tunnels: [Tunnel] = []

    /// Tunnels are shown A–Z everywhere; storage order is irrelevant.
    var sortedTunnels: [Tunnel] {
        tunnels.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    @Published private(set) var processes: [UUID: TunnelProcess] = [:]

    let dependencies = DependencyChecker()
    let sso = SSOLoginService()
    let mfa = MFACredentialService()

    /// Non-nil when a tunnel start is paused waiting for an MFA code.
    @Published var mfaPrompt: MFAPrompt?
    @Published var mfaErrorMessage: String?
    /// Tunnels waiting for the TOTP window to roll before a reused MFA code can
    /// be replaced (drives the "Waiting for a new MFA code…" row note).
    @Published private(set) var awaitingCodeRotation: Set<UUID> = []

    struct MFAPrompt: Identifiable {
        var id: UUID { tunnel.id }
        let tunnel: Tunnel
        let profileName: String
        let mfaSerial: String
    }

    /// Lifetime subscriptions (nested ObservableObjects → this controller).
    private var cancellables = Set<AnyCancellable>()
    /// Per-process state subscriptions, keyed by tunnel id so they're released
    /// when the process is torn down — otherwise the set grew on every start
    /// and leaked a subscription (and its dead process) for the app's lifetime.
    private var processObservers: [UUID: AnyCancellable] = [:]
    /// Tunnels that were running when the Mac went to sleep — restored at wake.
    private var restoreAfterWake: [Tunnel] = []
    /// Tunnels queued to start once the pending MFA code is accepted.
    /// Published so a tunnel shows `.connecting` the instant play is pressed —
    /// otherwise there's no feedback during the 1Password/Touch ID + STS window
    /// (and the freshOTP wait for a new code), and the app looks frozen.
    @Published private var pendingAfterMFA: [Tunnel] = []
    /// Profiles with a 1Password code fetch in flight (dedupe Touch ID prompts).
    private var opFetchInFlight: Set<String> = []

    private var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TunnelManager", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tunnels.json")
    }

    init() {
        load()
        observeSleepWake()
        sweepOrphanedLogs()
        observeNestedObjects()
    }

    /// Nested ObservableObjects don't forward their changes to a parent
    /// automatically, so views observing the controller (e.g. the AWS
    /// settings tab) went stale when a dependency install finished or an
    /// MFA session was cached. Re-publish on their behalf.
    private func observeNestedObjects() {
        for publisher in [mfa.objectWillChange, dependencies.objectWillChange, sso.objectWillChange] {
            publisher
                .sink { [weak self] in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
    }

    // MARK: - Sleep/wake

    /// SSM sessions don't survive sleep, but suspended child processes
    /// resume looking alive for minutes — green rows over dead tunnels.
    /// Stopping at sleep keeps the UI honest; wake restores through the
    /// normal start() path so expired credentials re-prompt for MFA
    /// instead of silently retrying with dead ones.
    private func observeSleepWake() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleSleep() }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification,
                           object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleWake() }
        }
    }

    private func handleSleep() {
        var toRestore = tunnels.filter { tunnel in
            let s = state(of: tunnel)
            return s.isActive || s == .connecting
        }
        // Tunnels paused on an MFA prompt have no running process yet, but the
        // user did ask for them — restore on wake too (they re-gate MFA then).
        // Otherwise sleeping mid-prompt silently dropped the intent.
        toRestore += pendingAfterMFA.filter { p in !toRestore.contains { $0.id == p.id } }
        restoreAfterWake = toRestore
        cancelMFAPrompt()
        stopAll()
    }

    private func handleWake() {
        guard !restoreAfterWake.isEmpty else { return }
        let toRestore = restoreAfterWake
        restoreAfterWake = []
        // Brief delay: the network isn't up in the first moments after wake.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            toRestore.forEach { self?.start($0) }
        }
    }

    // MARK: - Lifecycle

    func state(of tunnel: Tunnel) -> TunnelState {
        if let state = processes[tunnel.id]?.state { return state }
        // Queued for MFA but no subprocess yet — show connecting so the row
        // and icon react to the play press immediately, before auth returns.
        if pendingAfterMFA.contains(where: { $0.id == tunnel.id }) { return .connecting }
        return .idle
    }

    func toggle(_ tunnel: Tunnel) {
        if let proc = processes[tunnel.id], proc.state.isActive || proc.state == .connecting {
            teardown(tunnel.id)
        } else if pendingAfterMFA.contains(where: { $0.id == tunnel.id }) {
            // Queued waiting on MFA (shows connecting) — pressing stop cancels it.
            pendingAfterMFA.removeAll { $0.id == tunnel.id }
            if pendingAfterMFA.isEmpty { cancelMFAPrompt() }
        } else {
            start(tunnel)
        }
    }

    /// Stop a process and release both its dict slot and its state observer.
    private func teardown(_ id: UUID) {
        processes[id]?.stop()
        processes[id] = nil
        processObservers[id] = nil
    }

    func start(_ tunnel: Tunnel) {
        // MFA-gated profile with no valid cached credentials: pause into
        // the popover prompt instead of launching a subprocess that would
        // hang on an invisible interactive prompt.
        if tunnel.transport.usesAWS,
           let profileName = tunnel.profile,
           mfa.needsMFA(profileName: profileName),
           AWSConfigReader.profile(named: profileName) != nil {
            // Queue so a single code can restore several tunnels (wake case).
            if !pendingAfterMFA.contains(where: { $0.id == tunnel.id }) {
                pendingAfterMFA.append(tunnel)
            }

            // 1Password path runs HERE, not in the popover card — Touch ID
            // is system-wide, so the tunnel starts even if the popover is
            // closed. The manual card is only the fallback on failure.
            let defaults = UserDefaults.standard
            let opItem = (defaults.string(forKey: "onePasswordItem") ?? "")
                .trimmingCharacters(in: .whitespaces)
            if defaults.bool(forKey: "use1PasswordMFA"), !opItem.isEmpty {
                guard !opFetchInFlight.contains(profileName) else { return }
                opFetchInFlight.insert(profileName)
                mfaErrorMessage = nil
                Task { @MainActor in
                    defer { opFetchInFlight.remove(profileName) }
                    do {
                        let code = try await freshOTP(
                            item: opItem,
                            serial: AWSConfigReader.effectiveMFASerial(forProfile: profileName) ?? "",
                            profileName: profileName
                        )
                        _ = try await mfa.assumeRole(
                            profileName: profileName,
                            code: code,
                            awsPath: dependencies.awsPath ?? "/usr/local/bin/aws",
                            region: tunnel.regionOverride,
                            durationSeconds: max(defaults.integer(forKey: "mfaSessionHours"), 1) * 3600
                        )
                        let queued = pendingAfterMFA
                        pendingAfterMFA = []
                        queued.forEach { start($0) }
                    } catch {
                        // Fall back to the manual card with the failure visible.
                        mfaErrorMessage = error.localizedDescription
                        if mfaPrompt == nil {
                            mfaPrompt = MFAPrompt(
                                tunnel: tunnel,
                                profileName: profileName,
                                mfaSerial: AWSConfigReader.effectiveMFASerial(forProfile: profileName) ?? ""
                            )
                        }
                    }
                }
                return
            }

            if mfaPrompt == nil {
                mfaPrompt = MFAPrompt(
                    tunnel: tunnel,
                    profileName: profileName,
                    mfaSerial: AWSConfigReader.effectiveMFASerial(forProfile: profileName) ?? ""
                )
                mfaErrorMessage = nil
            }
            return
        }
        launchProcess(tunnel)
    }

    /// Fetch a 1Password OTP that AWS will actually accept: if the freshly
    /// read code is the one we just used for this MFA serial, wait for the
    /// TOTP window to roll and re-fetch, rather than submit a reused code that
    /// AWS rejects. Bounded so a genuinely-stuck fetch still surfaces.
    private func freshOTP(item: String, serial: String, profileName: String) async throws -> String {
        var code = try await OnePasswordService.fetchOTP(itemReference: item)
        guard !serial.isEmpty, mfa.wasRecentlyConsumed(serial: serial, code: code) else { return code }

        // The current code was just used for this device — flag the queued
        // tunnels so the UI explains the pause, then wait for a new code.
        let waitingIDs = pendingAfterMFA.filter { $0.profile == profileName }.map(\.id)
        awaitingCodeRotation.formUnion(waitingIDs)
        defer { awaitingCodeRotation.subtract(waitingIDs) }

        var waited = 0
        while mfa.wasRecentlyConsumed(serial: serial, code: code), waited < 35 {
            try await Task.sleep(for: .seconds(3))
            waited += 3
            code = try await OnePasswordService.fetchOTP(itemReference: item)
        }
        return code
    }

    func submitMFACode(_ code: String) {
        guard let prompt = mfaPrompt else { return }
        Task { @MainActor in
            do {
                let configuredHours = UserDefaults.standard.integer(forKey: "mfaSessionHours")
                _ = try await mfa.assumeRole(
                    profileName: prompt.profileName,
                    code: code,
                    awsPath: dependencies.awsPath ?? "/usr/local/bin/aws",
                    region: prompt.tunnel.regionOverride,
                    durationSeconds: (configuredHours > 0 ? configuredHours : 8) * 3600
                )
                mfaPrompt = nil
                mfaErrorMessage = nil
                // Re-route every queued tunnel through start(): tunnels on
                // this profile launch with the fresh credentials; tunnels on
                // a different MFA profile re-prompt instead of failing.
                let queued = pendingAfterMFA.isEmpty ? [prompt.tunnel] : pendingAfterMFA
                pendingAfterMFA = []
                queued.forEach { start($0) }
            } catch {
                mfaErrorMessage = error.localizedDescription
            }
        }
    }

    func cancelMFAPrompt() {
        mfaPrompt = nil
        mfaErrorMessage = nil
        pendingAfterMFA = []
    }

    private func launchProcess(_ tunnel: Tunnel) {
        let proc = TunnelProcess(
            tunnel: tunnel,
            awsPath: dependencies.awsPath ?? "/usr/local/bin/aws",
            // Captures `mfa` (not self) so each launch/reconnect reads the
            // live session from the cache rather than a stale snapshot.
            credentialsProvider: { [mfa] in
                tunnel.profile.flatMap { mfa.validCredentials(forProfile: $0) }
            }
        )
        // Re-publish controller changes when any process state changes,
        // so the icon and popover rows stay live.
        processObservers[tunnel.id] = proc.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
        processes[tunnel.id] = proc
        proc.start()
    }

    func stopAll() {
        processes.values.forEach { $0.stop() }
        processes.removeAll()
        processObservers.removeAll()
    }

    /// Retry action for a failed tunnel. If the failure was SSO expiry,
    /// runs `aws sso login` (browser flow) first, then restarts.
    func recover(_ tunnel: Tunnel) {
        let wasSSO = processes[tunnel.id]?.isSSOExpired ?? false
        teardown(tunnel.id)

        guard wasSSO, let profile = tunnel.profile else {
            start(tunnel)
            return
        }
        Task { @MainActor in
            let ok = await sso.login(
                profile: profile,
                awsPath: dependencies.awsPath ?? "/usr/local/bin/aws"
            )
            if ok { start(tunnel) }
        }
    }

    func startFavorites() {
        tunnels.filter(\.favorite).forEach(start)
    }

    // MARK: - Aggregate status for the menu bar icon

    enum AggregateStatus {
        case idle
        case active(count: Int)
        case connecting
        case error
    }

    var aggregateStatus: AggregateStatus {
        let states = processes.values.map(\.state)
        if states.contains(where: { if case .error = $0 { return true }; return false }) {
            return .error
        }
        // Pending MFA counts as connecting so the menu-bar glyph blinks the
        // moment play is pressed, not only once a subprocess exists.
        if states.contains(.connecting) || !pendingAfterMFA.isEmpty { return .connecting }
        let activeCount = states.filter(\.isActive).count
        return activeCount > 0 ? .active(count: activeCount) : .idle
    }

    // MARK: - Persistence

    func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let saved = try? JSONDecoder().decode([Tunnel].self, from: data) else { return }
        tunnels = saved
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(tunnels) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }

    func upsert(_ tunnel: Tunnel) {
        if let index = tunnels.firstIndex(where: { $0.id == tunnel.id }) {
            tunnels[index] = tunnel
        } else {
            tunnels.append(tunnel)
        }
        save()
    }

    func delete(_ tunnel: Tunnel) {
        teardown(tunnel.id)
        tunnels.removeAll { $0.id == tunnel.id }
        save()
        // Logs go with the tunnel — otherwise they orphan forever.
        let dir = Self.logsDirectory
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(tunnel.name).log"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(tunnel.name).log.1"))
    }

    static var logsDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/TunnelManager", isDirectory: true)
    }

    /// Remove log files whose tunnel no longer exists (deleted before this
    /// feature shipped, or renamed — the old name's logs become orphans).
    func sweepOrphanedLogs() {
        let valid = Set(tunnels.flatMap { ["\($0.name).log", "\($0.name).log.1"] })
        guard let files = try? FileManager.default
            .contentsOfDirectory(at: Self.logsDirectory, includingPropertiesForKeys: nil) else { return }
        for file in files
        where (file.lastPathComponent.hasSuffix(".log") || file.lastPathComponent.hasSuffix(".log.1"))
            && !valid.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Team sharing (no credentials in the file, definitions only)

    func exportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(tunnels)
    }

    func importData(_ data: Data) throws {
        let imported = try JSONDecoder().decode([Tunnel].self, from: data)
        for var tunnel in imported {
            // New IDs so imports never collide with existing entries.
            tunnel.id = UUID()
            tunnels.append(tunnel)
        }
        save()
    }
}
