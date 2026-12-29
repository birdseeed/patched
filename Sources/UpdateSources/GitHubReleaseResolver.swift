import Foundation

/// A public repository on github.com, written `owner/name`.
public struct GitHubRepository: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let owner: String
    public let name: String
    public var description: String { owner + "/" + name }

    /// nil unless the text is exactly `owner/name` in the characters GitHub allows for each.
    public init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2,
              parts[0].range(of: "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\\z", options: .regularExpression) != nil,
              parts[1].range(of: "^[A-Za-z0-9._-]{1,100}\\z", options: .regularExpression) != nil,
              parts[1] != ".", parts[1] != ".." else { return nil }
        owner = parts[0]; name = parts[1]
    }

    /// GitHub's record of the newest release that is neither a draft nor a prerelease.
    public var latestReleaseURL: URL { URL(string: "https://api.github.com/repos/\(owner)/\(name)/releases/latest")! }
    /// Owner and repository names are not case-sensitive on GitHub.
    var key: String { description.lowercased() }
}

/// Reads an app's latest release from GitHub. The record is untrusted and only says where to look: it must describe
/// a published release of the repository that was asked for, and the file must be one of that release's own. The
/// download then passes the same checks as any other update (the installed app's Team ID, notarisation, version).
public enum GitHubReleaseResolver {
    public static let accept = "application/vnd.github+json"
    static let maxAssets = 1000

    public static func resolve(repository: GitHubRepository, assetPrefix: String?, releases: GitHubReleaseStore,
                               environment: HostEnvironment) async -> Result<UpdateOffer, RefusalReason> {
        switch await releases.latest(repository) {
        case .failure(let reason): return .failure(reason)
        case .success(let data): return parse(data, repository: repository, assetPrefix: assetPrefix, environment: environment)
        }
    }

    public static func parse(_ data: Data, repository: GitHubRepository, assetPrefix: String? = nil,
                             environment: HostEnvironment) -> Result<UpdateOffer, RefusalReason> {
        guard data.count <= FetchLimits.feedBytes else { return .failure(.tooLarge) }
        guard let release = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tag = release["tag_name"] as? String, !tag.isEmpty, let page = release["html_url"] as? String,
              let assets = release["assets"] as? [Any], assets.count <= maxAssets else {
            return .failure(.malformedFeed("GitHub release"))
        }
        guard release["draft"] as? Bool == false, release["prerelease"] as? Bool == false else { return .failure(.noCompatibleItem) }
        // A renamed or transferred repository answers with its new address: the entry has to be updated, not followed.
        let base = "https://github.com/\(repository)/releases/"
        guard page.lowercased().hasPrefix(base.lowercased() + "tag/") else {
            return .failure(.invalidSource("the release is not in \(repository)"))
        }
        guard let version = version(fromTag: tag, repository: repository) else {
            return .failure(.unversioned("release tag is \"\(tag)\""))
        }

        struct Candidate { let rank: Int; let url: URL; let format: ArtifactFormat; let sha256: String?; let size: Int }
        var candidates: [Candidate] = []
        for case let asset as [String: Any] in assets {
            guard let name = asset["name"] as? String, asset["state"] as? String == "uploaded" else { continue }
            if let assetPrefix, !name.lowercased().hasPrefix(assetPrefix.lowercased()) { continue }
            guard let rank = rank(name, environment: environment) else { continue }
            guard let text = asset["browser_download_url"] as? String, let url = URL(string: text), url.isHTTPS,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  text.lowercased().hasPrefix(base.lowercased() + "download/") else {
                return .failure(.malformedFeed("a release file outside \(repository)"))
            }
            guard let size = asset["size"] as? Int, size > 0 else { return .failure(.malformedFeed("a release file with no size")) }
            // GitHub gives no digest for files uploaded before June 2025. One that is there has to be readable.
            var sha256: String?
            if let digest = asset["digest"], !(digest is NSNull) {
                guard let digest = digest as? String, digest.range(of: "^sha256:[0-9a-f]{64}\\z", options: .regularExpression) != nil else {
                    return .failure(.malformedFeed("a release file's digest"))
                }
                sha256 = String(digest.dropFirst(7))
            }
            candidates.append(Candidate(rank: rank, url: url, format: ArtifactFormat.infer(from: url), sha256: sha256, size: size))
        }
        guard let best = candidates.map(\.rank).min() else { return .failure(.noCompatibleItem) }
        let chosen = candidates.filter { $0.rank == best }
        // Two files that fit equally well are probably two different products: never guess between them.
        guard chosen.count == 1, let file = chosen.first else {
            return .failure(.invalidSource("the release has \(chosen.count) files that could be the app"))
        }
        return .success(UpdateOffer(displayVersion: version, downloadURL: file.url, sha256: file.sha256, length: file.size,
                                    format: file.format, source: .githubRelease(repository: repository, assetPrefix: assetPrefix),
                                    releaseNotes: .text(release["body"] as? String, format: .markdown, page: URL(string: page))))
    }

    /// How well a release file suits this Mac (lower is better), judged from its name; nil when it does not.
    static func rank(_ name: String, environment: HostEnvironment) -> Int? {
        let lower = name.lowercased()
        let format: Int
        if lower.hasSuffix(".dmg") { format = 0 } else if lower.hasSuffix(".zip") { format = 1 } else if lower.hasSuffix(".pkg") { format = 2 } else { return nil }
        func has(_ names: String) -> Bool {
            lower.range(of: "(?:^|[^a-z0-9])(?:" + names + ")(?:$|[^a-z0-9])", options: .regularExpression) != nil
        }
        if has("windows|win|win32|win64|linux|ubuntu|debian|android|ios|dsyms?|symbols|source|src") { return nil }
        let arm = has("arm64|aarch64|arm|apple[ ._-]?silicon"), intel = has("x86_64|x86-64|x64|amd64|intel")
        let architecture: Int
        if arm == intel { architecture = has("universal2?") || arm ? 0 : 10 }     // both named, universal, or unmarked
        else if arm { if environment.arch != .arm64 { return nil }; architecture = 0 }
        else { if environment.arch != .x86_64 { return nil }; architecture = 0 }
        return architecture + format
    }

    /// The version in a tag: digits and dots, after an optional "v", "version", "release" or the repository's own
    /// name ("v1.5", "release-2.0.1", "my-app-3.1"). Anything after the digits ("-beta.2", "-hotfix") is refused,
    /// because it cannot be compared with the app's own version.
    @_spi(Testing) public static func version(fromTag tag: String, repository: GitHubRepository) -> String? {
        let name = NSRegularExpression.escapedPattern(for: repository.name)
        guard let match = tag.range(of: "^(?:(?:\(name)|release|version|ver)[ ._/-]?)?v?\\.?(?=[0-9]+(?:\\.[0-9]+)*\\z)",
                                    options: [.regularExpression, .caseInsensitive]) else { return nil }
        let version = String(tag[match.upperBound...])
        return version.utf8.count <= 64 ? version : nil
    }
}

/// Fetches release records, keeping each repository's last good one.
///
/// GitHub allows 60 anonymous requests an hour for each public IP address, which a school or office shares. So a
/// record is reused for a few minutes (Update All checks each app again just before installing it), and once GitHub
/// says the limit is reached Patched stops asking for a while and uses the last good record, up to a week old. That is
/// safe: a record only locates a file, and the file must still match its digest and pass every other check.
public actor GitHubReleaseStore {
    public static let freshFor: TimeInterval = 5 * 60
    public static let backOff: TimeInterval = 15 * 60
    public static let usableFor: TimeInterval = 7 * 24 * 60 * 60
    private let fetcher: any HTTPFetching
    private let directory: URL?
    private let now: @Sendable () -> Date
    private var memo: [String: (data: Data, at: Date)] = [:]
    private var limitedUntil: Date?

    /// `cacheDirectory` nil keeps records in memory only.
    public init(fetcher: any HTTPFetching, cacheDirectory: URL? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetcher = fetcher; self.now = now
        directory = cacheDirectory?.appendingPathComponent("github-releases", isDirectory: true)
    }

    public func latest(_ repository: GitHubRepository) async -> Result<Data, RefusalReason> {
        let time = now(), last = lastGood(repository, at: time)
        /// What to say while GitHub refuses more requests: the last good record, when there is one.
        func limited() -> Result<Data, RefusalReason> {
            if let last { return .success(last.data) }
            return .failure(.rateLimited("GitHub"))
        }
        if let last, time.timeIntervalSince(last.at) < Self.freshFor { return .success(last.data) }
        if let limitedUntil, time < limitedUntil { return limited() }
        do {
            let data = try await fetcher.fetch(repository.latestReleaseURL, maxBytes: FetchLimits.feedBytes, accept: GitHubReleaseResolver.accept,
                                               userAgent: nil, allowedRedirectHosts: ["api.github.com"])
            keep(data, for: repository, at: time)
            return .success(data)
        } catch FetchError.http(403), FetchError.http(429) {
            limitedUntil = time.addingTimeInterval(Self.backOff)
            return limited()
        } catch {
            return .failure((error as? FetchError)?.refusal ?? .network(error.localizedDescription))
        }
    }

    private func file(_ repository: GitHubRepository) -> URL? {
        // "_" is not allowed in an owner's name, so no two repositories share a file.
        directory?.appendingPathComponent(repository.key.replacingOccurrences(of: "/", with: "_") + ".json")
    }

    private func lastGood(_ repository: GitHubRepository, at time: Date) -> (data: Data, at: Date)? {
        var found = memo[repository.key]
        if found == nil, let file = file(repository), let stored = try? BoundedFile.read(file, maxBytes: FetchLimits.feedBytes) {
            found = (stored.data, stored.modified)
        }
        // A date in the future (the clock was set back) says nothing about the record's age.
        guard let found, found.at <= time, time.timeIntervalSince(found.at) < Self.usableFor else { return nil }
        return found
    }

    private func keep(_ data: Data, for repository: GitHubRepository, at time: Date) {
        // Only something that reads as a release is worth falling back to.
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["tag_name"] is String else { return }
        memo[repository.key] = (data, time)
        guard let directory, let file = file(repository) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
