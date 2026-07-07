import Foundation

/// Temporary credentials from sts assume-role. Held in memory only —
/// never written to disk. Injected into tunnel subprocesses as env vars.
struct TempCredentials {
    let accessKeyId: String
    let secretAccessKey: String
    let sessionToken: String
    let expiration: Date
    /// Region resolved when the session was created (STS creds themselves
    /// are global — this records what API calls will target).
    let region: String?

    /// Valid with a 5-minute safety margin so a tunnel doesn't launch
    /// on credentials that die seconds later.
    var isValid: Bool { expiration > Date().addingTimeInterval(300) }

    /// Env for the subprocess. AWS_REGION included separately by caller.
    var environment: [String: String] {
        [
            "AWS_ACCESS_KEY_ID": accessKeyId,
            "AWS_SECRET_ACCESS_KEY": secretAccessKey,
            "AWS_SESSION_TOKEN": sessionToken,
        ]
    }
}

enum MFAError: LocalizedError {
    case badCode
    case profileMisconfigured
    case cliFailure(String)

    var errorDescription: String? {
        switch self {
        case .badCode: "Code rejected — check the authenticator and try again"
        case .profileMisconfigured: "Profile is missing role_arn or mfa_serial"
        case .cliFailure(let message): message
        }
    }
}

/// Performs sts assume-role with an MFA token code — the app's replacement
/// for the CLI's interactive prompt, which a GUI subprocess can never answer.
@MainActor
final class MFACredentialService: ObservableObject {
    @Published private(set) var cache: [String: TempCredentials] = [:]
    /// Last MFA token code accepted per serial. AWS rejects reuse of the same
    /// code, so a second tunnel on a device that just authed must wait for the
    /// next 30s window rather than resubmit the identical code.
    private var lastConsumedCode: [String: String] = [:]

    func validCredentials(forProfile name: String) -> TempCredentials? {
        guard let creds = cache[name], creds.isValid else { return nil }
        return creds
    }

    /// True if `code` is the one most recently accepted for `serial` — i.e.
    /// resubmitting it would hit AWS's MFA-reuse rejection.
    func wasRecentlyConsumed(serial: String, code: String) -> Bool {
        lastConsumedCode[serial] == code
    }

    func needsMFA(profileName: String) -> Bool {
        guard let profile = AWSConfigReader.profile(named: profileName),
              profile.roleArn != nil,
              AWSConfigReader.effectiveMFASerial(forProfile: profileName) != nil
        else { return false }
        return validCredentials(forProfile: profileName) == nil
    }

    func assumeRole(profileName: String, code: String, awsPath: String, region: String? = nil, durationSeconds: Int = 28800) async throws -> TempCredentials {
        guard let profile = AWSConfigReader.profile(named: profileName),
              let roleArn = profile.roleArn,
              let mfaSerial = AWSConfigReader.effectiveMFASerial(forProfile: profileName) else {
            throw MFAError.profileMisconfigured
        }

        var args = [
            "sts", "assume-role",
            "--role-arn", roleArn,
            "--role-session-name", "tunnel-manager",
            "--serial-number", mfaSerial,
            "--token-code", code,
            "--duration-seconds", String(durationSeconds),
            "--output", "json",
            "--profile", profile.sourceProfile ?? "default",
        ]
        if let effectiveRegion = region ?? profile.region {
            args += ["--region", effectiveRegion]
        }

        let (exitCode, stdout, stderr) = try await Self.run(awsPath, args)

        guard exitCode == 0 else {
            if stderr.contains("MultiFactorAuthentication failed")
                || stderr.contains("invalid MFA") {
                throw MFAError.badCode
            }
            throw MFAError.cliFailure(String(stderr.prefix(100)))
        }

        struct Response: Decodable {
            struct Credentials: Decodable {
                let AccessKeyId: String
                let SecretAccessKey: String
                let SessionToken: String
                let Expiration: String
            }
            let Credentials: Credentials
        }

        let response = try JSONDecoder().decode(Response.self, from: Data(stdout.utf8))
        let formatter = ISO8601DateFormatter()
        let creds = TempCredentials(
            accessKeyId: response.Credentials.AccessKeyId,
            secretAccessKey: response.Credentials.SecretAccessKey,
            sessionToken: response.Credentials.SessionToken,
            expiration: formatter.date(from: response.Credentials.Expiration) ?? Date().addingTimeInterval(3600),
            region: region ?? AWSConfigReader.effectiveRegion(forProfile: profileName)
        )
        cache[profileName] = creds
        lastConsumedCode[mfaSerial] = code
        return creds
    }

    private nonisolated static func run(
        _ path: String, _ args: [String], timeout: TimeInterval = 60
    ) async throws -> (Int32, String, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.environment = TunnelProcess.subprocessEnvironment()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        return try await withCheckedThrowingContinuation { continuation in
            // Resume exactly once — either the process ends or the watchdog
            // fires. The lock closes the race between the two.
            let lock = NSLock()
            var resumed = false
            func finish(_ result: Result<(Int32, String, String), Error>) {
                lock.lock()
                let already = resumed
                resumed = true
                lock.unlock()
                guard !already else { return }
                continuation.resume(with: result)
            }

            // Set the handler BEFORE run(): a fast-exiting process could
            // otherwise finish before the handler is attached, and the
            // continuation would never resume — a permanent hang.
            proc.terminationHandler = { p in
                let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                finish(.success((p.terminationStatus, out, err)))
            }

            do {
                try proc.run()
            } catch {
                finish(.failure(error))
                return
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard proc.isRunning else { return }
                proc.terminate()
                finish(.failure(MFAError.cliFailure("assume-role timed out after \(Int(timeout))s")))
            }
        }
    }
}
