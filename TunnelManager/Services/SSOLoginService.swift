import Foundation

/// Runs `aws sso login --profile X` — the CLI opens the browser itself,
/// this just tracks completion so the tunnel can be restarted after.
@MainActor
final class SSOLoginService: ObservableObject {
    @Published private(set) var loggingInProfile: String?

    func login(profile: String, awsPath: String) async -> Bool {
        loggingInProfile = profile
        defer { loggingInProfile = nil }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: awsPath)
        proc.arguments = ["sso", "login", "--profile", profile]
        proc.environment = TunnelProcess.subprocessEnvironment()

        // Discard output; the browser flow is the actual UI.
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ ok: Bool) {
                lock.lock(); let already = resumed; resumed = true; lock.unlock()
                guard !already else { return }
                continuation.resume(returning: ok)
            }
            // Handler before run(): a process that exits immediately (e.g. the
            // CLI erroring out instantly) must not slip past an unattached
            // handler and hang the continuation forever.
            proc.terminationHandler = { p in finish(p.terminationStatus == 0) }
            do {
                try proc.run()
            } catch {
                finish(false)
            }
        }
    }
}
