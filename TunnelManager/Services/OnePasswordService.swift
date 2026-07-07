import Foundation

/// Fetches the current TOTP code from 1Password via the official CLI.
/// The TOTP secret never enters this app: `op` returns only the ephemeral
/// 6-digit code, and authorization happens in 1Password's own biometric
/// prompt (requires "Integrate with 1Password CLI" in 1Password settings).
enum OnePasswordService {

    enum OPError: LocalizedError {
        case notInstalled
        case failed(String)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .notInstalled: "1Password CLI not found — brew install 1password-cli"
            case .failed(let message): message
            case .timedOut: "1Password didn't respond — approve the prompt and retry"
            }
        }
    }

    static func opPath() -> String? {
        ["/opt/homebrew/bin/op", "/usr/local/bin/op"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `itemReference` is an item name ("AWS") or op:// URL.
    static func fetchOTP(itemReference: String) async throws -> String {
        guard let path = opPath() else { throw OPError.notInstalled }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = ["item", "get", itemReference, "--otp"]
        proc.environment = TunnelProcess.subprocessEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Drain while running (see ECSTargetResolver for why).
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

                // Generous timeout: the user may need to touch the sensor.
                var timedOut = false
                DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                    if proc.isRunning {
                        timedOut = true
                        proc.terminate()
                    }
                }

                proc.waitUntilExit()
                group.wait()

                if timedOut {
                    continuation.resume(throwing: OPError.timedOut)
                    return
                }
                guard proc.terminationStatus == 0 else {
                    let err = String(data: errData, encoding: .utf8) ?? ""
                    continuation.resume(throwing: OPError.failed(String(err.prefix(120))))
                    return
                }
                let code = String(data: outData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .filter(\.isNumber) ?? ""
                if code.count == 6 {
                    continuation.resume(returning: code)
                } else {
                    continuation.resume(throwing: OPError.failed("Item returned no one-time password"))
                }
            }
        }
    }
}
