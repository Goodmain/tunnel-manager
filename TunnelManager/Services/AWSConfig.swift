import Foundation

struct AWSProfile: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let region: String?
    let isSSO: Bool
    let roleArn: String?
    let sourceProfile: String?
    let mfaSerial: String?

    var requiresMFA: Bool { mfaSerial != nil && roleArn != nil }
}

/// Reads profiles from ~/.aws/config — the app never stores credentials,
/// it shells out to the CLI which owns auth entirely.
enum AWSConfigReader {

    // Parsing ran on every SwiftUI render and keystroke (profileWarning,
    // regionResolvable, sessionEntries, …). Cache the result keyed by the
    // file's modification date so a hot settings view isn't re-reading and
    // re-parsing ~/.aws/config dozens of times a second on the main thread.
    private static let cacheLock = NSLock()
    private static var cache: (mtime: Date, profiles: [AWSProfile])?

    static func profiles() -> [AWSProfile] {
        let path = (NSHomeDirectory() as NSString).appendingPathComponent(".aws/config")
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date

        cacheLock.lock()
        if let cache, let mtime, cache.mtime == mtime {
            defer { cacheLock.unlock() }
            return cache.profiles
        }
        cacheLock.unlock()

        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        let parsed = parse(content)
        if let mtime {
            cacheLock.lock()
            cache = (mtime, parsed)
            cacheLock.unlock()
        }
        return parsed
    }

    /// Pure INI parse, split out from file IO so it's unit-testable.
    static func parse(_ content: String) -> [AWSProfile] {
        var result: [AWSProfile] = []
        var currentName: String?
        var currentProps: [String: String] = [:]

        func flush() {
            if let name = currentName {
                result.append(AWSProfile(
                    name: name,
                    region: currentProps["region"],
                    isSSO: currentProps.keys.contains { $0.hasPrefix("sso_") },
                    roleArn: currentProps["role_arn"],
                    sourceProfile: currentProps["source_profile"],
                    mfaSerial: currentProps["mfa_serial"]
                ))
            }
            currentProps = [:]
        }

        for rawLine in content.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                flush()
                let header = line.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                currentName = header == "default"
                    ? "default"
                    : header.replacingOccurrences(of: "profile ", with: "")
            } else if let eq = line.firstIndex(of: "="), !line.hasPrefix("#"), !line.hasPrefix(";") {
                let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                currentProps[key] = value
            }
        }
        flush()
        return result
    }

    static func profile(named name: String) -> AWSProfile? {
        profiles().first { $0.name == name }
    }

    /// mfa_serial resolved the friendly way: the profile's own value, or
    /// inherited down the source_profile chain (like aws-vault does; the
    /// AWS CLI itself does not inherit — declare it once in [default] and
    /// this app still finds it). Cycle-guarded.
    static func effectiveMFASerial(forProfile name: String) -> String? {
        effectiveMFASerial(forProfile: name, in: profiles())
    }

    static func effectiveMFASerial(forProfile name: String, in all: [AWSProfile]) -> String? {
        var current = name
        var visited = Set<String>()
        while let profile = all.first(where: { $0.name == current }), visited.insert(current).inserted {
            if let serial = profile.mfaSerial { return serial }
            guard let source = profile.sourceProfile else { return nil }
            current = source
        }
        return nil
    }

    static func region(forProfile name: String) -> String? {
        profiles().first { $0.name == name }?.region
    }

    /// Region resolved the way the app injects it: the profile's own region,
    /// else inherited through the source_profile chain.
    static func effectiveRegion(forProfile name: String) -> String? {
        effectiveRegion(forProfile: name, in: profiles())
    }

    static func effectiveRegion(forProfile name: String, in all: [AWSProfile]) -> String? {
        var current = name
        var visited = Set<String>()
        while let profile = all.first(where: { $0.name == current }), visited.insert(current).inserted {
            if let region = profile.region { return region }
            guard let source = profile.sourceProfile else { return nil }
            current = source
        }
        return nil
    }
}


/// Commercial AWS regions — static because the set is small, public, and
/// changes rarely; a live describe-regions call would itself need a region.
enum AWSRegions {
    static let all = [
        "us-east-1", "us-east-2", "us-west-1", "us-west-2",
        "ca-central-1", "ca-west-1", "sa-east-1",
        "eu-west-1", "eu-west-2", "eu-west-3",
        "eu-central-1", "eu-central-2", "eu-north-1",
        "eu-south-1", "eu-south-2",
        "ap-south-1", "ap-south-2",
        "ap-northeast-1", "ap-northeast-2", "ap-northeast-3",
        "ap-southeast-1", "ap-southeast-2", "ap-southeast-3",
        "ap-southeast-4", "ap-southeast-5",
        "ap-east-1", "me-south-1", "me-central-1",
        "af-south-1", "il-central-1",
    ]
}
