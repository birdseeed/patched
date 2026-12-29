import Foundation

/// Reads what someone pasted as an app's update source: a GitHub repository (its page, a page inside it, or
/// `owner/name`) or the https address of a Sparkle feed.
public enum UpdateSourceInput {
    public enum Problem: Error, Sendable, Equatable {
        case empty
        /// An http address: a feed that anyone on the network could change.
        case insecure
        /// A github.com address that names no repository.
        case notARepository
        case unreadable
    }

    public static let maxLength = 2048

    public static func parse(_ pasted: String) -> Result<UpdateSource, Problem> {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        guard text.utf8.count <= maxLength,
              !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else {
            return .failure(.unreadable)
        }
        if let repository = GitHubRepository(text) { return .success(.githubRelease(repository: repository)) }

        // "example.com/appcast.xml", as browsers show addresses.
        let address = text.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil ? "https://" + text : text
        guard let url = URL(string: address), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
              host.contains("."), url.user == nil, url.password == nil else { return .failure(.unreadable) }
        guard scheme == "https" else { return .failure(scheme == "http" ? .insecure : .unreadable) }

        // A feed kept in a repository, or attached to its releases, is still a feed.
        let isFeed = ["xml", "rss"].contains(url.pathExtension.lowercased())
        if ["github.com", "www.github.com"].contains(host), !isFeed {
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { return .failure(.notARepository) }
            let name = parts[1].lowercased().hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
            guard let repository = GitHubRepository(parts[0] + "/" + name) else { return .failure(.notARepository) }
            return .success(.githubRelease(repository: repository))
        }
        // An address with no path is a website, never a feed.
        guard !url.path.isEmpty, url.path != "/" || url.query != nil else { return .failure(.unreadable) }
        return .success(.sparkle(feed: url))
    }
}
