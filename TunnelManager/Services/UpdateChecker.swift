import Foundation

/// Checks GitHub Releases for a newer version than the running bundle.
@MainActor
final class UpdateChecker: ObservableObject {

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, url: URL)
        case failed(String)
    }

    @Published private(set) var status: Status = .idle

    private let releasesAPI = URL(string: "https://api.github.com/repos/Goodmain/tunnel-manager/releases/latest")!

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func check() async {
        status = .checking
        var request = URLRequest(url: releasesAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                status = .failed("No published releases yet")
                return
            }
            struct Release: Decodable {
                let tag_name: String
                let html_url: String
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            let latest = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            guard let url = URL(string: release.html_url) else {
                status = .failed("Malformed release URL")
                return
            }
            status = Self.isVersion(latest, newerThan: currentVersion)
                ? .available(version: latest, url: url)
                : .upToDate
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// Numeric component-wise comparison; missing components are 0.
    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }
}
