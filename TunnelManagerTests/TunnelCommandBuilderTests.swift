import XCTest
@testable import TunnelManager

final class TunnelCommandBuilderTests: XCTestCase {

    private func tunnel(
        transport: Transport,
        remoteHost: String = "db.internal",
        remotePort: Int = 5432,
        localPort: Int = 5432,
        profile: String? = "prod",
        regionOverride: String? = nil
    ) -> Tunnel {
        Tunnel(
            name: "t",
            remoteHost: remoteHost,
            remotePort: remotePort,
            localPort: localPort,
            transport: transport,
            profile: profile,
            regionOverride: regionOverride
        )
    }

    func testSSMBastionBuildsPortForwardingCommand() {
        let cmd = TunnelCommandBuilder.command(
            for: tunnel(transport: .ssmBastion(instanceId: "i-123")),
            awsPath: "/usr/bin/aws"
        )
        XCTAssertEqual(cmd.executable, "/usr/bin/aws")
        XCTAssertEqual(cmd.readyMarker, "Waiting for connections")
        XCTAssertEqual(cmd.arguments.prefix(4), ["ssm", "start-session", "--target", "i-123"])
        XCTAssertTrue(cmd.arguments.contains("host=db.internal,portNumber=5432,localPortNumber=5432"))
        // profile appended, region omitted (no override)
        XCTAssertEqual(indexPair(cmd.arguments, "--profile"), "prod")
        XCTAssertFalse(cmd.arguments.contains("--region"))
    }

    func testECSExecUsesResolvedTarget() {
        let cmd = TunnelCommandBuilder.command(
            for: tunnel(transport: .ecsExec(cluster: "c", service: "s")),
            awsPath: "/usr/bin/aws",
            resolvedTarget: "ecs:c_task_rt"
        )
        XCTAssertEqual(indexPair(cmd.arguments, "--target"), "ecs:c_task_rt")
    }

    func testInjectedCredentialsSkipProfileAndRegion() {
        let cmd = TunnelCommandBuilder.command(
            for: tunnel(transport: .ssmBastion(instanceId: "i-1"), regionOverride: "eu-west-1"),
            awsPath: "/usr/bin/aws",
            usingInjectedCredentials: true
        )
        XCTAssertFalse(cmd.arguments.contains("--profile"))
        XCTAssertFalse(cmd.arguments.contains("--region"))
    }

    func testRegionOverrideAppendedWhenSet() {
        let cmd = TunnelCommandBuilder.command(
            for: tunnel(transport: .ssmBastion(instanceId: "i-1"), regionOverride: "eu-west-1"),
            awsPath: "/usr/bin/aws"
        )
        XCTAssertEqual(indexPair(cmd.arguments, "--region"), "eu-west-1")
    }

    func testEICEndpointWithAndWithoutId() {
        let withId = TunnelCommandBuilder.command(
            for: tunnel(transport: .eicEndpoint(endpointId: "eice-1")),
            awsPath: "/usr/bin/aws"
        )
        XCTAssertEqual(withId.readyMarker, "Listening for connections")
        XCTAssertEqual(indexPair(withId.arguments, "--instance-connect-endpoint-id"), "eice-1")

        let noId = TunnelCommandBuilder.command(
            for: tunnel(transport: .eicEndpoint(endpointId: nil)),
            awsPath: "/usr/bin/aws"
        )
        XCTAssertFalse(noId.arguments.contains("--instance-connect-endpoint-id"))
    }

    func testSSHExpandsIdentityAndAppendsJumpHostLast() {
        let cmd = TunnelCommandBuilder.command(
            for: tunnel(transport: .ssh(jumpHost: "user@bastion", identityFile: "~/.ssh/id"), profile: nil),
            awsPath: "/usr/bin/aws"
        )
        XCTAssertEqual(cmd.executable, "/usr/bin/ssh")
        XCTAssertEqual(cmd.readyMarker, "")
        XCTAssertEqual(cmd.arguments.last, "user@bastion")
        XCTAssertEqual(indexPair(cmd.arguments, "-L"), "5432:db.internal:5432")
        let identity = indexPair(cmd.arguments, "-i")
        XCTAssertNotNil(identity)
        XCTAssertFalse(identity!.hasPrefix("~"), "tilde should be expanded")
    }

    // Returns the argument immediately following `flag`, or nil.
    private func indexPair(_ args: [String], _ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}
