import Foundation

/// Owns one running tunnel subprocess: launch, ready detection,
/// auto-reconnect with backoff, and clean termination.
///
/// Fixes vs v1:
/// - Subprocess gets an augmented PATH (GUI apps don't inherit the shell's,
///   and `aws ssm start-session` finds session-manager-plugin via PATH).
/// - stderr is buffered; the last lines become the visible error message
///   instead of failures vanishing into the reconnect loop.
/// - Everything is appended to ~/Library/Logs/TunnelManager/<name>.log.
@MainActor
final class TunnelProcess: ObservableObject {
    @Published private(set) var state: TunnelState = .idle {
        didSet {
            guard oldValue != state else { return }
            TunnelNotifier.stateChanged(tunnel: tunnel, from: oldValue, to: state)
        }
    }

    let tunnel: Tunnel
    private var process: Process?
    /// Kept so their readabilityHandlers can be torn down on stop/exit —
    /// a live handler retains its closure (and self) and keeps a dispatch
    /// source reading a defunct pipe.
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var reconnectAttempt = 0
    private var stopRequested = false
    private var stderrTail: [String] = []
    /// Targets that answered TargetNotConnected this run — a stale exec
    /// agent reports RUNNING but refuses sessions; don't re-pick it.
    private var refusedTargets: Set<String> = []
    private var lastResolvedTarget: String?
    private let awsPath: String
    /// Pulls the current MFA-derived credentials from the controller's cache.
    /// Re-read on every launch so a reconnect after an MFA refresh uses the
    /// new session instead of the dead snapshot captured at first start.
    private let credentialsProvider: () -> TempCredentials?
    /// Snapshot taken at the start of each launch. When present, --profile/
    /// --region args are skipped and AWS_REGION is set instead.
    private var credentials: TempCredentials?

    init(tunnel: Tunnel, awsPath: String, credentialsProvider: @escaping () -> TempCredentials? = { nil }) {
        self.tunnel = tunnel
        self.awsPath = awsPath
        self.credentialsProvider = credentialsProvider
    }

    var isSSOExpired: Bool {
        if case .error(let message) = state { return message.contains("SSO") }
        return false
    }

    var isAuthExpired: Bool {
        if case .error(let message) = state {
            return message.contains("SSO") || message.contains("MFA session")
        }
        return false
    }

    func start() {
        stopRequested = false
        reconnectAttempt = 0
        refusedTargets = []
        launch()
    }

    /// Detach the pipe read handlers so their closures (which capture self)
    /// and dispatch sources are released once the process is gone.
    private func clearReadabilityHandlers() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutPipe = nil
        stderrPipe = nil
    }

    func stop() {
        stopRequested = true
        clearReadabilityHandlers()
        if let proc = process, proc.isRunning {
            // Kill the whole subtree, not just the `aws` parent. `aws ssm
            // start-session` spawns session-manager-plugin, which holds the
            // local port; if it outlives its parent the port stays bound and
            // the next start fails with "port in use". SIGTERM, then SIGKILL
            // any straggler after a grace period.
            Self.terminateTree(pid: proc.processIdentifier)
        }
        process = nil
        state = .idle
    }

    /// SIGTERM a process and every descendant, then SIGKILL survivors after a
    /// short grace period. A GUI `Process` spawns its child in the parent's own
    /// process group, so signalling a process group would hit us too — walk the
    /// tree via `pgrep -P` instead. Descendants are collected before signalling,
    /// while the tree is still intact.
    nonisolated static func terminateTree(pid: pid_t) {
        let pids = descendants(of: pid) + [pid]
        for p in pids { kill(p, SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            for p in pids where kill(p, 0) == 0 { kill(p, SIGKILL) }
        }
    }

    private nonisolated static func descendants(of pid: pid_t) -> [pid_t] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do { try proc.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let children = String(data: data, encoding: .utf8)?
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) } ?? []
        return children + children.flatMap { descendants(of: $0) }
    }

    /// PATH a GUI app needs so the AWS CLI can find session-manager-plugin.
    /// Pure function — nonisolated so nonisolated services can call it.
    nonisolated static func subprocessEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/usr/local/bin"]
        let existing = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = (extra + [existing]).joined(separator: ":")
        return env
    }

    private func launch() {
        // Re-read credentials for this attempt so reconnects pick up a
        // refreshed MFA session instead of the one captured at first start.
        credentials = credentialsProvider()
        // Never launch on credentials that are already dead — the failure
        // would be slow, cryptic, and burned as a retry. Fail fast to the
        // exact state recover() knows how to fix with a fresh MFA code.
        if let credentials, !credentials.isValid {
            state = .error("MFA session expired — sign in")
            log("SKIP launch: credentials expired")
            return
        }
        state = .connecting
        stderrTail = []

        // ECS Exec targets are resolved fresh on every launch — the running
        // task changes on each deploy.
        if case .ecsExec(let cluster, let service) = tunnel.transport {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let awsArgs = self.credentials != nil
                        ? []
                        : Self.profileArgs(for: self.tunnel)
                    let envRegion = self.buildEnvironment()["AWS_REGION"] ?? "none"
                    self.log("RESOLVE cluster=\(cluster) service=\(service ?? "any") args=\(awsArgs.joined(separator: " ")) envRegion=\(envRegion) mfaCreds=\(self.credentials != nil)")
                    let resolved = try await ECSTargetResolver.resolve(
                        cluster: cluster,
                        service: service,
                        awsPath: self.awsPath,
                        awsArgs: awsArgs,
                        environment: self.buildEnvironment(),
                        excluding: self.refusedTargets
                    )
                    self.lastResolvedTarget = resolved.target
                    self.log("RESOLVED target \(resolved.target) (container \(resolved.containerName))")
                    guard !self.stopRequested else { return }
                    self.launchProcess(resolvedTarget: resolved.target)
                } catch {
                    let raw = error.localizedDescription
                    let friendly: String
                    if raw.contains("ExpiredToken") || raw.contains("security token included in the request is expired") {
                        friendly = "MFA session expired — sign in"
                    } else if raw.contains("not authorized to perform: sts:AssumeRole") {
                        friendly = "AssumeRole denied — profile may be missing mfa_serial"
                    } else {
                        friendly = raw
                    }
                    self.state = .error(friendly)
                    self.log("RESOLVE FAIL \(raw)")
                }
            }
        } else {
            launchProcess(resolvedTarget: nil)
        }
    }

    private static func profileArgs(for tunnel: Tunnel) -> [String] {
        var args: [String] = []
        if let profile = tunnel.profile { args += ["--profile", profile] }
        if let region = tunnel.regionOverride { args += ["--region", region] }
        return args
    }

    private func buildEnvironment() -> [String: String] {
        var env = Self.subprocessEnvironment()
        if let credentials {
            env.merge(credentials.environment) { _, new in new }
            let region = tunnel.regionOverride
                ?? tunnel.profile.flatMap(AWSConfigReader.region(forProfile:))
            if let region { env["AWS_REGION"] = region }
        }
        return env
    }

    private func launchProcess(resolvedTarget: String?) {
        let command = TunnelCommandBuilder.command(
            for: tunnel,
            awsPath: awsPath,
            usingInjectedCredentials: credentials != nil,
            resolvedTarget: resolvedTarget
        )
        log("LAUNCH \(command.executable) \(command.arguments.joined(separator: " "))")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: command.executable)
        proc.arguments = command.arguments
        proc.environment = buildEnvironment()

        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr
        stdoutPipe = stdout
        stderrPipe = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let line = String(data: handle.availableData, encoding: .utf8),
                  !line.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.log("OUT \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
                self?.handleOutput(line, readyMarker: command.readyMarker)
            }
        }

        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let line = String(data: handle.availableData, encoding: .utf8),
                  !line.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.log("ERR \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
                self?.handleStderr(line)
            }
        }

        proc.terminationHandler = { [weak self] p in
            Task { @MainActor [weak self] in
                self?.handleTermination(exitCode: p.terminationStatus)
            }
        }

        do {
            try proc.run()
            process = proc

            // ssh -N has no ready output: if it survives 2s, call it active.
            if command.readyMarker.isEmpty {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    if let self, self.process?.isRunning == true, case .connecting = self.state {
                        self.state = .active(since: .now)
                        self.reconnectAttempt = 0
                    }
                }
            } else {
                // session-manager-plugin block-buffers stdout when it's a pipe,
                // so its "Waiting for connections" marker often never reaches
                // us and the tunnel appears stuck connecting even though the
                // local port is open and forwarding. Probe the port directly.
                startPortReadinessProbe(localPort: tunnel.localPort)
            }
        } catch {
            state = .error("Couldn't launch: \(error.localizedDescription)")
            log("FAIL \(error.localizedDescription)")
        }
    }

    private func handleOutput(_ line: String, readyMarker: String) {
        guard !readyMarker.isEmpty, line.contains(readyMarker) else { return }
        markActive()
    }

    private func markActive() {
        guard case .connecting = state else { return }
        state = .active(since: .now)
        reconnectAttempt = 0
        refusedTargets = []
    }

    /// Poll the local port until the forwarder has bound it, then flip to
    /// active. Independent of the plugin's (buffered, unreliable) stdout.
    private func startPortReadinessProbe(localPort: Int) {
        Task { @MainActor [weak self] in
            // ~30s of polling; the port usually opens within 1–2s of launch.
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !self.stopRequested else { return }
                guard case .connecting = self.state else { return }
                guard self.process?.isRunning == true else { return }
                if Self.localPortIsBound(localPort) {
                    self.log("READY local port \(localPort) is open")
                    self.markActive()
                    return
                }
            }
        }
    }

    /// True once something (our forwarder) holds 127.0.0.1:port — detected by
    /// a bind attempt failing with EADDRINUSE. Doesn't open a forwarded
    /// connection the way a connect() probe would.
    nonisolated static func localPortIsBound(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(truncatingIfNeeded: port)).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return false }   // bound freely → nobody listening yet
        return errno == EADDRINUSE        // taken → forwarder is up
    }

    private func handleStderr(_ line: String) {
        stderrTail.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
        if stderrTail.count > 10 { stderrTail.removeFirst() }
        if line.contains("TargetNotConnected"), let target = lastResolvedTarget {
            refusedTargets.insert(target)
            log("REFUSED \(target) — will try another container on reconnect")
        }
    }

    /// User-configurable via General → Reconnection.
    private var maxReconnectAttempts: Int {
        let stored = UserDefaults.standard.integer(forKey: "reconnectMaxAttempts")
        return stored > 0 ? stored : 5
    }

    private var reconnectDelay: Double {
        let stored = UserDefaults.standard.integer(forKey: "reconnectDelaySeconds")
        return stored > 0 ? Double(stored) : 5
    }

    private func handleTermination(exitCode: Int32) {
        process = nil
        clearReadabilityHandlers()
        log("EXIT code \(exitCode)")
        guard !stopRequested else { return }

        if exitCode != 0 {
            let message = classifyError()
            // Auth problems won't fix themselves — don't burn retries on them.
            let isAuthError = message.contains("SSO") || message.contains("credentials") || message.contains("MFA session")
            if tunnel.autoReconnect, !isAuthError, reconnectAttempt < maxReconnectAttempts {
                scheduleReconnect()
            } else {
                state = .error(message)
            }
        } else if tunnel.autoReconnect, reconnectAttempt < maxReconnectAttempts {
            // Clean exit while we wanted it running (e.g. SSM max duration).
            scheduleReconnect()
        } else {
            state = .idle
        }
    }

    private func scheduleReconnect() {
        reconnectAttempt += 1
        let delay = reconnectDelay
        state = .connecting
        log("RECONNECT attempt \(reconnectAttempt)/\(maxReconnectAttempts) in \(Int(delay))s")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !self.stopRequested else { return }
            self.launch()
        }
    }

    /// Turn raw stderr into a short, actionable message for the popover row.
    private func classifyError() -> String {
        Self.classify(stderrTail: stderrTail, localPort: tunnel.localPort)
    }

    /// Pure stderr → user-facing message mapping, split out from the instance
    /// so the whole table is unit-testable without a running process.
    nonisolated static func classify(stderrTail: [String], localPort: Int) -> String {
        let combined = stderrTail.joined(separator: " ")
        if combined.contains("token has expired")
            || combined.contains("Token for") && combined.contains("does not exist")
            || combined.contains("SSO session") {
            return "SSO session expired — sign in"
        }
        if combined.contains("ExpiredToken") || combined.contains("security token included in the request is expired") {
            return "MFA session expired — sign in"
        }
        if combined.contains("not authorized to perform: sts:AssumeRole") {
            return "AssumeRole denied — profile may be missing mfa_serial"
        }
        if combined.contains("SessionManagerPlugin is not found") {
            return "session-manager-plugin not found"
        }
        if combined.contains("Unable to locate credentials") {
            return "No credentials for profile"
        }
        if combined.contains("must specify a region") {
            return "No region — add one to the profile or set an override"
        }
        if combined.contains("TargetNotConnected") {
            return "Bastion not reachable via SSM"
        }
        if combined.contains("address already in use") || combined.contains("AddressInUse") {
            return "Local port \(localPort) already in use"
        }
        // Fall back to the last real stderr line so nothing is ever silent.
        let lastLine = stderrTail.last(where: { !$0.isEmpty }) ?? "Unknown error"
        return String(lastLine.prefix(80))
    }

    // MARK: - Logging

    private var logWriteCount = 0

    /// At 1 MB the log is renamed over <name>.log.1 (replacing the previous
    /// snapshot) and a fresh file starts — each tunnel caps at ~2 MB total.
    ///
    /// Checked periodically rather than once per run: the old once-only latch
    /// meant a long-lived, chatty tunnel never rotated. Once every 50 writes
    /// avoids a stat() on every single line while still bounding growth.
    private func rotateLogIfNeeded(_ file: URL) {
        logWriteCount += 1
        guard logWriteCount % 50 == 1 else { return }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attributes[.size] as? Int,
              size > 1_000_000 else { return }
        let archived = file.deletingPathExtension().appendingPathExtension("log.1")
        try? FileManager.default.removeItem(at: archived)
        try? FileManager.default.moveItem(at: file, to: archived)
    }

    private func log(_ message: String) {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/TunnelManager", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(tunnel.name).log")
        rotateLogIfNeeded(file)
        let stamp = ISO8601DateFormatter().string(from: .now)
        let line = "\(stamp) \(message)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? line.data(using: .utf8)?.write(to: file)
        }
    }
}
