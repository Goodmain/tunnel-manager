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

        do {
            try proc.run()
        } catch {
            return false
        }

        return await withCheckedContinuation { continuation in
            proc.terminationHandler = { p in
                continuation.resume(returning: p.terminationStatus == 0)
            }
        }
    }
}
