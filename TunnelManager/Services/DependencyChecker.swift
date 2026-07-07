import Foundation

/// Tracks required CLI tools. Paths are resolved synchronously (cheap file
/// checks, so `awsPath` is available immediately at launch); version probes
/// run in the background — the old synchronous `--version` calls on the
/// main thread were what froze the settings window on first open.
@MainActor
final class DependencyChecker: ObservableObject {

    struct Dependency: Identifiable {
        let id: String            // binary name
        let displayName: String
        let brewArgs: [String]
        var path: String?
        var version: String?
        var status: Status

        enum Status: Equatable {
            case checking
            case ok
            case missing
            case installing
            case failed(String)
        }

        var brewCommandText: String { "brew " + brewArgs.joined(separator: " ") }
    }

    @Published private(set) var dependencies: [Dependency]

    var awsPath: String? { dependencies.first { $0.id == "aws" }?.path }
    var sessionManagerPluginPath: String? { dependencies.first { $0.id == "session-manager-plugin" }?.path }

    nonisolated private static let searchPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]

    init() {
        dependencies = [
            Dependency(id: "aws", displayName: "aws cli",
                       brewArgs: ["install", "awscli"],
                       path: Self.find("aws"), version: nil, status: .checking),
            Dependency(id: "session-manager-plugin", displayName: "session-manager-plugin",
                       brewArgs: ["install", "--cask", "session-manager-plugin"],
                       path: Self.find("session-manager-plugin"), version: nil, status: .checking),
            Dependency(id: "op", displayName: "1password cli",
                       brewArgs: ["install", "--cask", "1password-cli"],
                       path: Self.find("op"), version: nil, status: .checking),
        ]
        Task { await probeVersions() }
    }

    nonisolated private static func find(_ tool: String) -> String? {
        searchPaths
            .map { "\($0)/\(tool)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func probeVersions() async {
        for index in dependencies.indices {
            guard let path = dependencies[index].path else {
                dependencies[index].status = .missing
                continue
            }
            let version = await Self.probeVersion(binary: dependencies[index].id, at: path)
            dependencies[index].version = version
            dependencies[index].status = .ok
        }
    }

    /// `<tool> --version`, off the main thread, drain-safe, 10s cap.
    nonisolated private static func probeVersion(binary: String, at path: String) async -> String? {
        guard let output = await runProcess(path, ["--version"], timeout: 10) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        switch binary {
        case "aws":
            // "aws-cli/2.17.5 Python/3.11 ..."
            return trimmed.split(separator: " ").first
                .map { "v" + $0.replacingOccurrences(of: "aws-cli/", with: "") }
        default:
            // session-manager-plugin and op print the bare version.
            let bare = trimmed.split(separator: "\n").first.map(String.init) ?? trimmed
            return bare.hasPrefix("v") ? bare : "v\(bare)"
        }
    }

    // MARK: - Install

    func install(_ id: String) {
        guard let index = dependencies.firstIndex(where: { $0.id == id }) else { return }
        guard let brew = Self.find("brew") else {
            dependencies[index].status = .failed("Homebrew not found — run: \(dependencies[index].brewCommandText)")
            return
        }
        dependencies[index].status = .installing
        let args = dependencies[index].brewArgs
        Task { [weak self] in
            let error = await Self.runBrew(brew: brew, args: args)
            guard let self, let idx = self.dependencies.firstIndex(where: { $0.id == id }) else { return }
            if let error {
                self.dependencies[idx].status = .failed(error)
            } else {
                self.dependencies[idx].path = Self.find(id)
                if let path = self.dependencies[idx].path {
                    self.dependencies[idx].version = await Self.probeVersion(binary: id, at: path)
                    self.dependencies[idx].status = .ok
                } else {
                    self.dependencies[idx].status = .failed("Installed but not found on PATH")
                }
            }
        }
    }

    /// nil on success, short error message on failure.
    nonisolated private static func runBrew(brew: String, args: [String]) async -> String? {
        // brew installs to user-writable dirs; casks needing sudo will fail
        // here and surface the copyable command instead.
        let output = await runProcess(brew, args, timeout: 600, captureStderrOnFailure: true)
        return output == nil ? nil : output   // runProcess returns stderr only on failure in this mode
    }

    /// Shared drain-while-running subprocess helper.
    /// Default mode: returns stdout on success, nil on failure/timeout.
    /// captureStderrOnFailure mode: returns nil on success, stderr on failure.
    nonisolated private static func runProcess(
        _ path: String, _ args: [String],
        timeout: TimeInterval,
        captureStderrOnFailure: Bool = false
    ) async -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.environment = TunnelProcess.subprocessEnvironment()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do { try proc.run() } catch {
            return captureStderrOnFailure ? error.localizedDescription : nil
        }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var outData = Data()
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                var timedOut = false
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if proc.isRunning { timedOut = true; proc.terminate() }
                }
                proc.waitUntilExit()
                group.wait()

                let succeeded = proc.terminationStatus == 0 && !timedOut
                if captureStderrOnFailure {
                    if succeeded { continuation.resume(returning: nil) }
                    else {
                        let err = String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let last = err.split(separator: "\n").last.map(String.init) ?? "brew failed"
                        continuation.resume(returning: timedOut ? "Install timed out" : String(last.prefix(140)))
                    }
                } else {
                    // Some tools (aws) print --version to stderr.
                    let combined = (outData + errData)
                    continuation.resume(returning: succeeded
                        ? String(data: combined, encoding: .utf8)
                        : nil)
                }
            }
        }
    }
}
