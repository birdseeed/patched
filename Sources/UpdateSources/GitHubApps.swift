import Foundation
import CryptoKit

/// Patched's signed list of apps whose updates are GitHub releases, kept beside the curated catalogue
/// (`catalogue/github-apps.json` and its `.sig`). An entry only says which repository to look at: every install still
/// has to pass the installed app's Team ID, notarisation and version checks. The user's `catalogue.json` and the curated
/// catalogue both win over it.
///
/// It is a file of its own rather than a source kind in `catalogue.json` because Patched's catalogue decoder refuses
/// kinds it does not know: one there would make every copy of Patched released before this one reject the whole catalogue.
///
/// A downloaded list replaces the built-in one, under the same rules as the catalogue: its Ed25519 signature verifies
/// with the release key over `signingContext` and the bytes, it has not expired, and its serial never goes down.
public struct GitHubAppList: Sendable, Equatable {
    public static let maxBytes = 256 * 1024
    public static let url = URL(string: "https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/github-apps.json")!
    public static let signatureURL = URL(string: "https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/github-apps.json.sig")!
    public static let signingContext = Data("patched-github-apps-v1\n".utf8)

    /// 0 for the built-in list; a downloaded list counts up from 1.
    public let serial: Int
    public let expires: Date?
    /// Always `.githubRelease`, by bundle ID.
    public let sources: [String: UpdateSource]

    public init(serial: Int, expires: Date?, sources: [String: UpdateSource]) {
        self.serial = serial; self.expires = expires; self.sources = sources
    }

    /// What Patched knows without the network. Keep `catalogue/github-apps.json` a superset of it.
    public static let baseline = GitHubAppList(serial: 0, expires: nil, sources: [
        // Jamf Compliance Editor
        "com.jamf.complianceeditor": .githubRelease(repository: GitHubRepository("Jamf-Concepts/jamf-compliance-editor")!),
        // Jamf Printer Manager
        "com.jamf.ce.printermanager": .githubRelease(repository: GitHubRepository("jamf/jamf-printer-manager")!),
    ])

    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
        init(_ message: String) { self.message = message }
    }

    /// The signature file is one line: a base64 64-byte Ed25519 signature, as
    /// `scripts/release-signing.swift sign-github-apps` writes it.
    public static func verifySignature(_ data: Data, signatureText: String,
                                       publicKeyBase64: String = CuratedCatalogue.publicKeyBase64) -> Bool {
        let text = signatureText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard data.count <= maxBytes, text.utf8.count <= 128, let signature = Data(base64Encoded: text), signature.count == 64,
              let keyBytes = Data(base64Encoded: publicKeyBase64), keyBytes.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else { return false }
        return key.isValidSignature(signature, for: signingContext + data)
    }

    /// Verifies the signature, then decodes, then refuses an expired list.
    public static func verified(_ data: Data, signatureText: String, now: Date,
                                publicKeyBase64: String = CuratedCatalogue.publicKeyBase64) throws -> GitHubAppList {
        guard verifySignature(data, signatureText: signatureText, publicKeyBase64: publicKeyBase64) else {
            throw Invalid("the signature does not verify")
        }
        let list = try decode(data)
        if let expires = list.expires, expires <= now { throw Invalid("expired") }
        return list
    }

    /// Strict: unknown keys, wrong types and duplicates are refused.
    /// `{"version":1,"serial":1,"expires":"2027-06-30T00:00:00Z","apps":[{"bundleID":"…","repository":"owner/name","assetPrefix":"…","note":"…"}]}`
    public static func decode(_ data: Data) throws -> GitHubAppList {
        guard data.count <= maxBytes else { throw Invalid("larger than \(maxBytes) bytes") }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Invalid("not a JSON object") }
        try reject(root, allowed: ["version", "serial", "expires", "apps"], where: "top level")
        guard root["version"] as? Int == 1 else { throw Invalid("\"version\" must be 1") }
        guard let serial = root["serial"] as? Int, serial >= 1 else { throw Invalid("\"serial\" must be a whole number of 1 or more") }
        guard let expiresText = root["expires"] as? String, let expires = ISO8601DateFormatter().date(from: expiresText) else {
            throw Invalid("\"expires\" must be an ISO 8601 date and time, such as 2027-06-30T00:00:00Z")
        }
        guard let apps = root["apps"] as? [Any], apps.count <= 2000 else { throw Invalid("\"apps\" must be an array of at most 2000 entries") }
        var sources: [String: UpdateSource] = [:]
        for (index, raw) in apps.enumerated() {
            let place = "apps[\(index)]"
            guard let app = raw as? [String: Any] else { throw Invalid("\(place) must be an object") }
            try reject(app, allowed: ["bundleID", "repository", "assetPrefix", "note"], where: place)
            guard let bundleID = app["bundleID"] as? String, BundleIDSyntax.isValid(bundleID) else {
                throw Invalid("\(place): \"bundleID\" must be a bundle ID")
            }
            guard sources[bundleID] == nil else { throw Invalid("\(place): duplicate bundleID \(bundleID)") }
            guard let text = app["repository"] as? String, let repository = GitHubRepository(text) else {
                throw Invalid("\(place): \"repository\" must be a GitHub repository, written owner/name")
            }
            var assetPrefix: String?
            if let value = app["assetPrefix"] {
                guard let prefix = value as? String, prefix.range(of: "^[A-Za-z0-9][A-Za-z0-9._+-]{0,99}\\z", options: .regularExpression) != nil else {
                    throw Invalid("\(place): \"assetPrefix\" must be the start of a file name")
                }
                assetPrefix = prefix
            }
            if let note = app["note"], !(note is String) { throw Invalid("\(place): \"note\" must be a string") }
            sources[bundleID] = .githubRelease(repository: repository, assetPrefix: assetPrefix)
        }
        return GitHubAppList(serial: serial, expires: expires, sources: sources)
    }

    private static func reject(_ dict: [String: Any], allowed: Set<String>, where place: String) throws {
        let unknown = Set(dict.keys).subtracting(allowed).sorted()
        if !unknown.isEmpty { throw Invalid("\(place): unknown key(s) \(unknown.map { "\"\($0)\"" }.joined(separator: ", "))") }
    }
}

/// Supplies the list of apps released on GitHub a check should use.
public protocol GitHubAppsProviding: Sendable {
    func githubApps() async -> GitHubAppList
}

/// Downloads the signed list at most once a day, keeps the last verified copy in the cache directory, and falls
/// back to that copy (or the built-in list) when the network fails or a download does not verify. The cached copy is
/// verified again every time it is read, so a file changed on disk is never trusted.
public actor GitHubAppsProvider: GitHubAppsProviding {
    public static let ttl: TimeInterval = 24 * 60 * 60
    private let fetcher: any HTTPFetching
    private let dataFile: URL
    private let signatureFile: URL
    private let publicKey: String
    private let now: @Sendable () -> Date
    private var memo: (list: GitHubAppList, at: Date)?

    public init(fetcher: any HTTPFetching, cacheDirectory: URL? = nil, publicKeyBase64: String = CuratedCatalogue.publicKeyBase64,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetcher = fetcher
        let directory: URL
        if let cacheDirectory { directory = cacheDirectory }
        else if RealStateTripwire.isActive {
            try? RealStateTripwire.check("default GitHub app list cache")
            directory = URL(fileURLWithPath: "/dev/null/patched-forbidden-cache", isDirectory: true)
        } else { directory = CaskIndexProvider.defaultCacheDirectory }
        dataFile = directory.appendingPathComponent("github-apps.json")
        signatureFile = directory.appendingPathComponent("github-apps.json.sig")
        publicKey = publicKeyBase64
        self.now = now
    }

    public func githubApps() async -> GitHubAppList {
        let time = now()
        if let memo, time.timeIntervalSince(memo.at) < Self.ttl, !Self.expired(memo.list, at: time) { return memo.list }
        let chosen = await load(at: time)
        memo = (chosen, time)
        return chosen
    }

    static func expired(_ list: GitHubAppList, at time: Date) -> Bool { list.expires.map { $0 <= time } ?? false }

    private func cached(at time: Date) -> (list: GitHubAppList, fresh: Bool)? {
        guard let data = try? BoundedFile.read(dataFile, maxBytes: GitHubAppList.maxBytes),
              let signature = try? BoundedFile.read(signatureFile, maxBytes: 1024),
              let list = try? GitHubAppList.verified(data.data, signatureText: String(decoding: signature.data, as: UTF8.self),
                                                       now: time, publicKeyBase64: publicKey) else { return nil }
        return (list, time.timeIntervalSince(data.modified) < Self.ttl)
    }

    private func load(at time: Date) async -> GitHubAppList {
        let cache = cached(at: time)
        if let cache, cache.fresh { return cache.list }
        let fallback = cache?.list ?? .baseline
        do {
            let data = try await fetcher.fetch(GitHubAppList.url, maxBytes: GitHubAppList.maxBytes)
            let signature = try await fetcher.fetch(GitHubAppList.signatureURL, maxBytes: 1024)
            let text = String(decoding: signature, as: UTF8.self)
            let fetched = try GitHubAppList.verified(data, signatureText: text, now: time, publicKeyBase64: publicKey)
            // Never go back to an older list than one already accepted (a replayed, still unexpired file).
            guard fetched.serial >= (cache?.list.serial ?? 0) else { return fallback }
            store(data, signature: signature)
            return fetched
        } catch {
            return fallback
        }
    }

    private func store(_ data: Data, signature: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dataFile.deletingLastPathComponent(), withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        for (file, bytes) in [(dataFile, data), (signatureFile, signature)] {
            try? bytes.write(to: file, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
    }
}

/// A fixed list, the built-in one by default: for tests, and for anything that must not touch the network.
public struct StaticGitHubAppsProvider: GitHubAppsProviding {
    public let list: GitHubAppList
    public init(_ list: GitHubAppList = .baseline) { self.list = list }
    public func githubApps() async -> GitHubAppList { list }
}
