import XCTest
@testable import TunnelManager

final class AWSConfigTests: XCTestCase {

    private let sample = """
    [default]
    region = us-east-1

    [profile dev]
    region = eu-west-1
    sso_start_url = https://x.awsapps.com/start

    [profile prod]
    role_arn = arn:aws:iam::123:role/Admin
    source_profile = base
    # a comment line
    ; another comment

    [profile base]
    mfa_serial = arn:aws:iam::123:mfa/me
    region = eu-central-1
    """

    func testParsesNamedProfilesAndDefault() {
        let profiles = AWSConfigReader.parse(sample)
        let names = Set(profiles.map(\.name))
        XCTAssertEqual(names, ["default", "dev", "prod", "base"])
    }

    func testStripsProfilePrefixButKeepsDefault() {
        let profiles = AWSConfigReader.parse(sample)
        XCTAssertTrue(profiles.contains { $0.name == "dev" })
        XCTAssertTrue(profiles.contains { $0.name == "default" })
        XCTAssertFalse(profiles.contains { $0.name == "profile dev" })
    }

    func testDetectsSSOProfile() {
        let profiles = AWSConfigReader.parse(sample)
        XCTAssertTrue(profiles.first { $0.name == "dev" }!.isSSO)
        XCTAssertFalse(profiles.first { $0.name == "prod" }!.isSSO)
    }

    func testIgnoresCommentLines() {
        let profiles = AWSConfigReader.parse(sample)
        let prod = profiles.first { $0.name == "prod" }!
        // Comment lines must not leak into props.
        XCTAssertNil(prod.region)
        XCTAssertEqual(prod.roleArn, "arn:aws:iam::123:role/Admin")
    }

    func testRequiresMFAOnlyWithRoleAndSerial() {
        let profiles = AWSConfigReader.parse(sample)
        // prod has role_arn but its mfa_serial is inherited, so on its own it's not requiresMFA.
        XCTAssertFalse(profiles.first { $0.name == "prod" }!.requiresMFA)
        XCTAssertFalse(profiles.first { $0.name == "base" }!.requiresMFA)
    }

    func testMFASerialInheritedThroughSourceProfileChain() {
        let profiles = AWSConfigReader.parse(sample)
        let serial = AWSConfigReader.effectiveMFASerial(forProfile: "prod", in: profiles)
        XCTAssertEqual(serial, "arn:aws:iam::123:mfa/me")
    }

    func testRegionInheritedThroughChain() {
        let profiles = AWSConfigReader.parse(sample)
        // prod has no region of its own; inherits base's.
        XCTAssertEqual(AWSConfigReader.effectiveRegion(forProfile: "prod", in: profiles), "eu-central-1")
        // dev has its own.
        XCTAssertEqual(AWSConfigReader.effectiveRegion(forProfile: "dev", in: profiles), "eu-west-1")
    }

    func testChainCycleDoesNotHang() {
        let cyclic = """
        [profile a]
        source_profile = b
        [profile b]
        source_profile = a
        """
        let profiles = AWSConfigReader.parse(cyclic)
        XCTAssertNil(AWSConfigReader.effectiveMFASerial(forProfile: "a", in: profiles))
        XCTAssertNil(AWSConfigReader.effectiveRegion(forProfile: "a", in: profiles))
    }

    func testUnknownProfileResolvesNil() {
        let profiles = AWSConfigReader.parse(sample)
        XCTAssertNil(AWSConfigReader.effectiveMFASerial(forProfile: "nope", in: profiles))
    }
}
