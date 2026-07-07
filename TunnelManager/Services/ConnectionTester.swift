import Foundation

/// Runs a staged, real connection test from the tunnel editor:
/// 1. Credentials — sts get-caller-identity with the tunnel's auth
/// 2. Target — resolve/verify the transport's endpoint
/// 3. Forwarding — start an actual session on a throwaway local port,
///    wait for the ready marker, then tear it down.
@MainActor
final class ConnectionTester: ObservableObject {

    enum Stage: String, CaseIterable, Identifiable {
        case credentials = "Credentials"
        case target = "Target"
        case forwarding = "Port forwarding"
        var id: String { rawValue }
    }

    enum StageState: Equatable {
        case pending, running
        case ok(String)
        case failed(String)
    }

    @Published var states: [Stage: StageState] = [:]
    @Published var running = false
    @Published var needsMFA = false

    var hasRun: Bool { !states.isEmpty }

    func reset() {
        states = [:]
        needsMFA = false
    }

    func run(tunnel: Tunnel, mfa: MFACredentialService, awsPath: String) async {
        running = true
        needsMFA = false
        states = [.credentials: .running, .target: .pending, .forwarding: .pending]
        defer { running = false }

        var env = TunnelProcess.subprocessEnvironment()
        var injected = false

        // ---- Stage 1: credentials
        if tunnel.transport.usesAWS {
            guard let profileName = tunnel.profile else {
                states[.credentials] = .failed("No profile selected")
                return
            }
            if mfa.needsMFA(profileName: profileName) {
                needsMFA = true
                states[.credentials] = .failed("MFA session required — enter a code below")
                return
            }
            if let creds = mfa.validCredentials(forProfile: profileName) {
                env.merge(creds.environment) { _, new in new }
                let region = tunnel.regionOverride ?? AWSConfigReader.region(forProfile: profileName)
                if let region { env["AWS_REGION"] = region }
                injected = true
            }
            var args = ["sts", "get-caller-identity", "--output", "json"]
            if !injected { args += Self.profileArgs(tunnel) }

            switch await Self.run(awsPath, args, env, timeout: 15) {
            case .success(let out):
                struct Identity: Decodable { let Arn: String }
                let arn = (try? JSONDecoder().decode(Identity.self, from: Data(out.utf8)))?.Arn
                states[.credentials] = .ok(Self.shortArn(arn) ?? "Signed in")
            case .failure(let error):
                states[.credentials] = .failed(error.message)
                return
            }
        } else {
            states[.credentials] = .ok("Not needed for SSH")
        }

        // ---- Stage 2: target
        states[.target] = .running
        var resolvedTarget: String?

        switch tunnel.transport {
        case .ecsExec(let cluster, let service):
            do {
                let resolved = try await ECSTargetResolver.resolve(
                    cluster: cluster, service: service, awsPath: awsPath,
                    awsArgs: injected ? [] : Self.profileArgs(tunnel),
                    environment: env
                )
                resolvedTarget = resolved.target
                states[.target] = .ok("task \(resolved.taskId.prefix(8))… · container \(resolved.containerName)")
            } catch {
                states[.target] = .failed(error.localizedDescription)
                return
            }

        case .ssmBastion(let instanceId):
            var args = ["ssm", "describe-instance-information",
                        "--filters", "Key=InstanceIds,Values=\(instanceId)",
                        "--output", "json"]
            if !injected { args += Self.profileArgs(tunnel) }
            switch await Self.run(awsPath, args, env, timeout: 15) {
            case .success(let out):
                struct Info: Decodable {
                    struct Item: Decodable { let PingStatus: String? }
                    let InstanceInformationList: [Item]
                }
                let status = (try? JSONDecoder().decode(Info.self, from: Data(out.utf8)))?
                    .InstanceInformationList.first?.PingStatus
                if status == "Online" {
                    states[.target] = .ok("Bastion online via SSM")
                } else {
                    states[.target] = .failed(status.map { "Bastion \($0)" } ?? "Bastion not registered with SSM")
                    return
                }
            case .failure(let error):
                states[.target] = .failed(error.message)
                return
            }

        case .eicEndpoint:
            states[.target] = .ok("Endpoint selected at start")

        case .ssh(let jumpHost, let identityFile):
            var args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
                        "-o", "StrictHostKeyChecking=accept-new"]
            if let identityFile {
                args += ["-i", (identityFile as NSString).expandingTildeInPath]
            }
            args += [jumpHost, "exit"]
            switch await Self.run("/usr/bin/ssh", args, env, timeout: 12) {
            case .success:
                states[.target] = .ok("Jump host reachable")
            case .failure(let error):
                states[.target] = .failed(error.message)
                return
            }
        }

        // ---- Stage 3: real forwarding on a throwaway port
        states[.forwarding] = .running
        var testTunnel = tunnel
        testTunnel.localPort = Int.random(in: 49152...64999)
        let command = TunnelCommandBuilder.command(
            for: testTunnel, awsPath: awsPath,
            usingInjectedCredentials: injected,
            resolvedTarget: resolvedTarget
        )
        if let failure = await Self.waitReady(command, env: env, timeout: 25) {
            states[.forwarding] = .failed(failure)
        } else {
            states[.forwarding] = .ok("Session established and closed (test port \(testTunnel.localPort))")
        }
    }

    // MARK: - Helpers

    private static func profileArgs(_ tunnel: Tunnel) -> [String] {
        var args: [String] = []
        if let profile = tunnel.profile { args += ["--profile", profile] }
        if let region = tunnel.regionOverride { args += ["--region", region] }
        return args
    }

    private static func shortArn(_ arn: String?) -> String? {
        guard let arn else { return nil }
        // arn:aws:sts::123456789012:assumed-role/DevOps/session → role + account
        let parts = arn.split(separator: ":")
        let account = parts.count > 4 ? String(parts[4]) : ""
        let tail = arn.components(separatedBy: "/").dropFirst().first ?? ""
        return tail.isEmpty ? arn : "\(tail) · \(account)"
    }

    /// Run to completion; success = stdout, failure = short stderr.
    nonisolated private static func run(
        _ path: String, _ args: [String], _ env: [String: String], timeout: TimeInterval
    ) async -> Result<String, StringError> {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.environment = env
        let outPipe = Pipe(); let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do { try proc.run() } catch {
            return .failure(StringError(error.localizedDescription))
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var outData = Data(); var errData = Data()
                let group = DispatchGroup()
                group.enter(); DispatchQueue.global().async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave()
                }
                group.enter(); DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave()
                }
                var timedOut = false
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if proc.isRunning { timedOut = true; proc.terminate() }
                }
                proc.waitUntilExit()
                group.wait()
                if proc.terminationStatus == 0 && !timedOut {
                    continuation.resume(returning: .success(String(data: outData, encoding: .utf8) ?? ""))
                } else if timedOut {
                    continuation.resume(returning: .failure(StringError("Timed out")))
                } else {
                    let err = String(data: errData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "failed"
                    let last = err.split(separator: "\n").last.map(String.init) ?? err
                    continuation.resume(returning: .failure(StringError(String(last.prefix(160)))))
                }
            }
        }
    }

    struct StringError: Error, Equatable { let message: String
        init(_ message: String) { self.message = message } }

    /// Launch the forwarding command, wait for its ready marker (or 2.5s of
    /// survival for SSH), then terminate. nil = success, else failure text.
    nonisolated private static func waitReady(
        _ command: TunnelCommand, env: [String: String], timeout: TimeInterval
    ) async -> String? {

        /// Lock-guarded shared state so handlers on arbitrary queues are
        /// Swift-6 clean: no captured vars, no non-Sendable local funcs.
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            private var stderrTail = ""
            var proc: Process?
            var outPipe: Pipe?
            var errPipe: Pipe?
            var continuation: CheckedContinuation<String?, Never>?

            func appendStderr(_ text: String) {
                lock.lock()
                stderrTail = String(text.suffix(160))
                lock.unlock()
            }

            func tail() -> String {
                lock.lock(); defer { lock.unlock() }
                return stderrTail
            }

            func finish(_ result: String?) {
                lock.lock()
                guard !finished else { lock.unlock(); return }
                finished = true
                let resumeWith = continuation
                continuation = nil
                let process = proc
                outPipe?.fileHandleForReading.readabilityHandler = nil
                errPipe?.fileHandleForReading.readabilityHandler = nil
                lock.unlock()
                if process?.isRunning == true { process?.terminate() }
                resumeWith?.resume(returning: result)
            }
        }

        let state = State()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: command.executable)
        proc.arguments = command.arguments
        proc.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        state.proc = proc
        state.outPipe = outPipe
        state.errPipe = errPipe

        let marker = command.readyMarker

        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            state.continuation = continuation

            if !marker.isEmpty {
                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    guard let text = String(data: handle.availableData, encoding: .utf8) else { return }
                    if text.contains(marker) { state.finish(nil) }
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                if let text = String(data: handle.availableData, encoding: .utf8), !text.isEmpty {
                    state.appendStderr(text)
                }
            }
            proc.terminationHandler = { process in
                let tail = state.tail().trimmingCharacters(in: .whitespacesAndNewlines)
                state.finish(tail.isEmpty
                    ? "Session ended (exit \(process.terminationStatus))"
                    : tail)
            }

            do { try proc.run() } catch {
                state.finish(error.localizedDescription)
                return
            }

            if marker.isEmpty {
                // ssh -N prints nothing on success — alive after 2.5s = ready.
                DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) {
                    if proc.isRunning { state.finish(nil) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                state.finish("Timed out waiting for the session")
            }
        }
    }
}
