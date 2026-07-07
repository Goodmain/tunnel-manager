import XCTest
import Darwin
@testable import TunnelManager

final class TunnelProcessTests: XCTestCase {

    // MARK: - Error classification

    func testClassifiesSSOExpiry() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["Error loading SSO session"], localPort: 5432),
            "SSO session expired — sign in"
        )
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["the SSO token has expired"], localPort: 5432),
            "SSO session expired — sign in"
        )
    }

    func testClassifiesMFAExpiry() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["An error occurred (ExpiredToken)"], localPort: 5432),
            "MFA session expired — sign in"
        )
    }

    func testClassifiesAssumeRoleDenied() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["User is not authorized to perform: sts:AssumeRole"], localPort: 5432),
            "AssumeRole denied — profile may be missing mfa_serial"
        )
    }

    func testClassifiesMissingPlugin() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["SessionManagerPlugin is not found"], localPort: 5432),
            "session-manager-plugin not found"
        )
    }

    func testClassifiesMissingCredentials() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["Unable to locate credentials"], localPort: 5432),
            "No credentials for profile"
        )
    }

    func testClassifiesMissingRegion() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["You must specify a region"], localPort: 5432),
            "No region — add one to the profile or set an override"
        )
    }

    func testClassifiesTargetNotConnected() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["TargetNotConnected: not connected"], localPort: 5432),
            "Bastion not reachable via SSM"
        )
    }

    func testClassifiesPortInUseWithTheActualPort() {
        XCTAssertEqual(
            TunnelProcess.classify(stderrTail: ["bind: address already in use"], localPort: 54331),
            "Local port 54331 already in use"
        )
    }

    func testUnknownErrorFallsBackToLastNonEmptyLineTruncated() {
        let long = String(repeating: "x", count: 200)
        let result = TunnelProcess.classify(stderrTail: ["", long, ""], localPort: 5432)
        XCTAssertEqual(result, String(long.prefix(80)))
        XCTAssertEqual(result.count, 80)
    }

    func testEmptyStderrGivesUnknownError() {
        XCTAssertEqual(TunnelProcess.classify(stderrTail: [], localPort: 5432), "Unknown error")
    }

    // MARK: - Local port readiness probe

    func testLocalPortIsBoundFalseWhenNothingListening() {
        let port = Self.freeEphemeralPort()
        XCTAssertFalse(TunnelProcess.localPortIsBound(port))
    }

    func testLocalPortIsBoundTrueWhileHeld() {
        let (fd, port) = Self.boundListeningSocket()
        defer { close(fd) }
        XCTAssertTrue(TunnelProcess.localPortIsBound(port))
    }

    // MARK: - helpers

    /// Bind, read the assigned port, then release it so it's free for the test.
    private static func freeEphemeralPort() -> Int {
        let (fd, port) = boundListeningSocket()
        close(fd)
        return port
    }

    /// Open a listening socket on 127.0.0.1:<ephemeral> and return (fd, port).
    private static func boundListeningSocket() -> (Int32, Int) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        precondition(fd >= 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // let the kernel pick a free port
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bound == 0)
        precondition(Darwin.listen(fd, 1) == 0)
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        return (fd, Int(UInt16(bigEndian: out.sin_port)))
    }
}
