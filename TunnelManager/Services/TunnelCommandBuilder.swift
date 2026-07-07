import Foundation

/// Builds the subprocess invocation for a tunnel. The rest of the app
/// never cares which transport a tunnel uses — it just gets a command.
struct TunnelCommand {
    let executable: String
    let arguments: [String]
    /// A line of process output that signals the tunnel is ready.
    let readyMarker: String
}

enum TunnelCommandBuilder {

    static func command(
        for tunnel: Tunnel,
        awsPath: String,
        sshPath: String = "/usr/bin/ssh",
        usingInjectedCredentials: Bool = false,
        resolvedTarget: String? = nil
    ) -> TunnelCommand {
        switch tunnel.transport {

        case .ssmBastion, .ecsExec:
            let target: String
            if case .ssmBastion(let instanceId) = tunnel.transport {
                target = instanceId
            } else {
                // Resolved just before launch by ECSTargetResolver.
                target = resolvedTarget ?? ""
            }
            var args = [
                "ssm", "start-session",
                "--target", target,
                "--document-name", "AWS-StartPortForwardingSessionToRemoteHost",
                "--parameters",
                "host=\(tunnel.remoteHost),portNumber=\(tunnel.remotePort),localPortNumber=\(tunnel.localPort)",
            ]
            if !usingInjectedCredentials { args += awsCommonArgs(for: tunnel) }
            // session-manager-plugin prints this once the local listener is up.
            return TunnelCommand(executable: awsPath, arguments: args,
                                 readyMarker: "Waiting for connections")

        case .eicEndpoint(let endpointId):
            // open-tunnel needs a private IP, not a hostname — resolve first.
            // Resolution happens in TunnelProcess before launch; here we pass
            // the (possibly already-resolved) host through.
            var args = [
                "ec2-instance-connect", "open-tunnel",
                "--private-ip-address", tunnel.remoteHost,
                "--remote-port", String(tunnel.remotePort),
                "--local-port", String(tunnel.localPort),
            ]
            if let endpointId {
                args += ["--instance-connect-endpoint-id", endpointId]
            }
            if !usingInjectedCredentials { args += awsCommonArgs(for: tunnel) }
            return TunnelCommand(executable: awsPath, arguments: args,
                                 readyMarker: "Listening for connections")

        case .ssh(let jumpHost, let identityFile):
            var args = [
                "-N",
                "-L", "\(tunnel.localPort):\(tunnel.remoteHost):\(tunnel.remotePort)",
                "-o", "ExitOnForwardFailure=yes",
                "-o", "ServerAliveInterval=30",
            ]
            if let identityFile {
                args += ["-i", (identityFile as NSString).expandingTildeInPath]
            }
            args.append(jumpHost)
            // ssh -N prints nothing on success; treat launch without an
            // immediate exit as ready (handled by TunnelProcess grace timer).
            return TunnelCommand(executable: sshPath, arguments: args, readyMarker: "")
        }
    }

    /// --profile always when set; --region only on explicit override.
    /// When regionOverride is nil the CLI resolves region from ~/.aws/config,
    /// which removes the profile/region mismatch class of errors.
    private static func awsCommonArgs(for tunnel: Tunnel) -> [String] {
        var args: [String] = []
        if let profile = tunnel.profile { args += ["--profile", profile] }
        if let region = tunnel.regionOverride { args += ["--region", region] }
        return args
    }
}
