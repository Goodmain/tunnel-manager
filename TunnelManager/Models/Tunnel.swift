import Foundation

/// How the tunnel reaches the remote host. Mirrors the segmented control
/// in the tunnel editor: SSM bastion / EIC endpoint / SSH.
enum Transport: Codable, Hashable {
    /// AWS-StartPortForwardingSessionToRemoteHost through a bastion instance.
    case ssmBastion(instanceId: String)
    /// Same SSM forwarding, but through a running ECS Fargate task with
    /// ECS Exec enabled — the no-EC2 answer. The current task is resolved
    /// at start time since task IDs churn on every deploy.
    case ecsExec(cluster: String, service: String?)
    /// EC2 Instance Connect Endpoint — no bastion instance required.
    /// `endpointId` may be nil to let the CLI auto-select the endpoint in the VPC.
    case eicEndpoint(endpointId: String?)
    /// Classic `ssh -L` through a jump host. No AWS APIs after connect.
    case ssh(jumpHost: String, identityFile: String?)

    var displayName: String {
        switch self {
        case .ssmBastion: return "SSM · bastion"
        case .ecsExec: return "SSM · ECS task"
        case .eicEndpoint: return "EIC endpoint"
        case .ssh: return "SSH"
        }
    }

    var usesAWS: Bool {
        if case .ssh = self { return false }
        return true
    }
}

/// Deployment environment tag — drives the colored badge in lists.
enum DeployEnvironment: String, Codable, CaseIterable, Identifiable {
    case dev, staging, prod
    var id: String { rawValue }
}

struct Tunnel: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var remoteHost: String
    var remotePort: Int
    var localPort: Int
    var transport: Transport
    /// Optional so existing tunnels.json files keep decoding.
    var environment: DeployEnvironment? = nil
    /// AWS profile name from ~/.aws/config. Ignored for SSH transport.
    var profile: String?
    /// nil = inherit region from the profile. Only set when the user
    /// explicitly overrides — the command builder omits --region when nil.
    var regionOverride: String?
    var autoReconnect: Bool = true
    /// Started automatically on launch when "Start favorite tunnels" is on.
    var favorite: Bool = false

    /// Mono subtitle shown in list rows, e.g. "5439 → host:5439 · eu-west-1".
    /// The region only appears when overridden, so exceptions are visible.
    var subtitle: String {
        var s = "\(localPort) → \(remoteHost):\(remotePort)"
        if let region = regionOverride { s += " · \(region)" }
        return s
    }
}

/// Runtime state of a tunnel — drives row tint and the status bar icon.
enum TunnelState: Equatable {
    case idle
    case connecting
    case active(since: Date)
    case error(String)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }
}
