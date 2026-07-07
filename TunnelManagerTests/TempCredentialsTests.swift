import XCTest
@testable import TunnelManager

final class TempCredentialsTests: XCTestCase {

    private func creds(expiration: Date, region: String? = "eu-west-1") -> TempCredentials {
        TempCredentials(accessKeyId: "AKIA", secretAccessKey: "secret",
                        sessionToken: "token", expiration: expiration, region: region)
    }

    func testValidWithComfortableMargin() {
        XCTAssertTrue(creds(expiration: Date().addingTimeInterval(3600)).isValid)
    }

    func testInvalidWhenExpired() {
        XCTAssertFalse(creds(expiration: Date().addingTimeInterval(-1)).isValid)
    }

    func testInvalidInsideFiveMinuteSafetyMargin() {
        // 100s left is under the 300s margin → treated as not valid.
        XCTAssertFalse(creds(expiration: Date().addingTimeInterval(100)).isValid)
    }

    func testEnvironmentCarriesTheThreeAWSKeysAndNoRegion() {
        let env = creds(expiration: Date().addingTimeInterval(3600)).environment
        XCTAssertEqual(env["AWS_ACCESS_KEY_ID"], "AKIA")
        XCTAssertEqual(env["AWS_SECRET_ACCESS_KEY"], "secret")
        XCTAssertEqual(env["AWS_SESSION_TOKEN"], "token")
        // Region is injected separately by the caller, never in `environment`.
        XCTAssertNil(env["AWS_REGION"])
        XCTAssertEqual(env.count, 3)
    }
}
