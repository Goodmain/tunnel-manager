import XCTest
@testable import TunnelManager

final class ModelTests: XCTestCase {

    func testTransportDisplayNameAndUsesAWS() {
        XCTAssertEqual(Transport.ssmBastion(instanceId: "i").displayName, "SSM · bastion")
        XCTAssertEqual(Transport.ecsExec(cluster: "c", service: nil).displayName, "SSM · ECS task")
        XCTAssertEqual(Transport.eicEndpoint(endpointId: nil).displayName, "EIC endpoint")
        XCTAssertEqual(Transport.ssh(jumpHost: "h", identityFile: nil).displayName, "SSH")

        XCTAssertTrue(Transport.ssmBastion(instanceId: "i").usesAWS)
        XCTAssertTrue(Transport.ecsExec(cluster: "c", service: nil).usesAWS)
        XCTAssertTrue(Transport.eicEndpoint(endpointId: nil).usesAWS)
        XCTAssertFalse(Transport.ssh(jumpHost: "h", identityFile: nil).usesAWS)
    }

    func testSubtitleShowsRegionOnlyWhenOverridden() {
        var t = Tunnel(name: "x", remoteHost: "h", remotePort: 5432, localPort: 5439,
                       transport: .ssmBastion(instanceId: "i"), profile: "p")
        XCTAssertEqual(t.subtitle, "5439 → h:5432")
        t.regionOverride = "eu-west-1"
        XCTAssertEqual(t.subtitle, "5439 → h:5432 · eu-west-1")
    }

    func testTunnelCodableRoundTrip() throws {
        let original = Tunnel(name: "db", remoteHost: "h", remotePort: 5432, localPort: 5432,
                              transport: .ecsExec(cluster: "c", service: "svc"),
                              environment: .prod, profile: "prod", regionOverride: "eu-west-1",
                              autoReconnect: false, favorite: true)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Tunnel.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testTunnelDecodesWithoutOptionalEnvironment() throws {
        // Older tunnels.json files have no `environment` key — must still decode.
        let json = """
        {"id":"\(UUID().uuidString)","name":"n","remoteHost":"h","remotePort":1,"localPort":2,
         "transport":{"ssmBastion":{"instanceId":"i"}},"autoReconnect":true,"favorite":false}
        """
        let decoded = try JSONDecoder().decode(Tunnel.self, from: Data(json.utf8))
        XCTAssertNil(decoded.environment)
        XCTAssertNil(decoded.profile)
    }

    func testTunnelStateEquatableAndIsActive() {
        XCTAssertTrue(TunnelState.active(since: Date()).isActive)
        XCTAssertFalse(TunnelState.idle.isActive)
        XCTAssertFalse(TunnelState.connecting.isActive)
        XCTAssertFalse(TunnelState.error("x").isActive)
        XCTAssertEqual(TunnelState.error("boom"), TunnelState.error("boom"))
        XCTAssertNotEqual(TunnelState.error("a"), TunnelState.error("b"))
    }
}
