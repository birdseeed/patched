import Foundation
import CryptoKit

/// Patched's own per-app knowledge, kept as signed data so it can change without a new release of the app:
/// which feed or Homebrew cask an app uses, apps that have no update of their own (a helper updated with its
/// main app, for example), and developer installer packages for apps owned by the system.
///
/// It only ever says where to look. Every install still has to pass the usual checks: the installed app's Team ID,
/// notarisation, and the app's own Sparkle key where it pins one. The user's `catalogue.json` always wins over it.
///
/// The app ships a baseline (the compiled-in `BuiltInCatalogue` and `VendorPackages`). A downloaded catalogue
/// replaces the baseline entirely, but only when its Ed25519 signature verifies with the key built into Patched,
/// it has not expired, and its serial is not lower than the last one accepted.
public struct CuratedCatalogue: Sendable, Equatable {
    public static let maxBytes = 256 * 1024
    /// Served from the repository, so a catalogue change needs a signed commit, not a release.
    public static let url = URL(string: "https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/catalogue.json")!
    public static let signatureURL = URL(string: "https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/catalogue.json.sig")!
    /// The release key (the same one `PatchedReleaseKey` holds in UpdateInstaller; a check keeps the two equal).
    /// Signatures cover `signingContext` followed by the file's bytes, so a catalogue signature can never stand in
    /// for a release signature or the other way round.
    public static let publicKeyBase64 = "3pXCQuK7pRsCXKXhXwld3tJw+yisZpSMKef3OjEsk/k="
    public static let signingContext = Data("patched-catalogue-v1\n".utf8)

    /// 0 for the compiled-in baseline; a downloaded catalogue counts up from 1.
    public let serial: Int
    /// After this the catalogue is no longer used (nil only for the baseline).
    public let expires: Date?
    /// Update sources by bundle ID.
    public let feeds: [String: UpdateSource]
    /// Bundle IDs with no update of their own: shown as such, never matched to a cask by guesswork.
    public let noSource: Set<String>
    /// Developer installer packages by bundle ID (see `VendorPackageRoute`).
    public let vendorPackages: [String: VendorPackageRoute]

    public init(serial: Int, expires: Date?, feeds: [String: UpdateSource], noSource: Set<String> = [],
                vendorPackages: [String: VendorPackageRoute] = [:]) {
        self.serial = serial; self.expires = expires; self.feeds = feeds; self.noSource = noSource; self.vendorPackages = vendorPackages
    }

    /// What Patched knows without the network.
    public static let baseline = CuratedCatalogue(serial: 0, expires: nil, feeds: BuiltInCatalogue.feeds,
                                                  vendorPackages: VendorPackages.baselineRoutes)

    // MARK: The catalogue in use

    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeCatalogue = baseline
    /// The catalogue the last check used: the baseline until a verified download is loaded. `VendorPackages`
    /// reads its routes from here, so the app, the installer and the command line agree within one process.
    public static var active: CuratedCatalogue { lock.withLock { activeCatalogue } }
    public static func activate(_ catalogue: CuratedCatalogue) { lock.withLock { activeCatalogue = catalogue } }

    // MARK: Verification

    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
        init(_ message: String) { self.message = message }
    }

    /// The signature file is one line: a base64 64-byte Ed25519 signature, as `scripts/release-signing.swift sign-catalogue` writes it.
    public static func verifySignature(_ data: Data, signatureText: String, publicKeyBase64: String = publicKeyBase64) -> Bool {
        let text = signatureText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard data.count <= maxBytes, text.utf8.count <= 128, let signature = Data(base64Encoded: text), signature.count == 64,
              let keyBytes = Data(base64Encoded: publicKeyBase64), keyBytes.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else { return false }
        return key.isValidSignature(signature, for: signingContext + data)
    }

    /// Verifies the signature, then decodes, then refuses an expired catalogue.
    public static func verified(_ data: Data, signatureText: String, now: Date,
                                publicKeyBase64: String = publicKeyBase64) throws -> CuratedCatalogue {
        guard verifySignature(data, signatureText: signatureText, publicKeyBase64: publicKeyBase64) else {
            throw Invalid("the signature does not verify")
        }
        let catalogue = try decode(data)
        if let expires = catalogue.expires, expires <= now { throw Invalid("expired") }
        return catalogue
    }

    // MARK: Decoding (strict: unknown keys, wrong types and duplicates are refused)

    public static func decode(_ data: Data) throws -> CuratedCatalogue {
        guard data.count <= maxBytes else { throw Invalid("larger than \(maxBytes) bytes") }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Invalid("not a JSON object") }
        try reject(root, allowed: ["version", "serial", "expires", "apps"], where: "top level")
        guard root["version"] as? Int == 1 else { throw Invalid("\"version\" must be 1") }
        guard let serial = root["serial"] as? Int, serial >= 1 else { throw Invalid("\"serial\" must be a whole number of 1 or more") }
        guard let expiresText = root["expires"] as? String, let expires = ISO8601DateFormatter().date(from: expiresText) else {
            throw Invalid("\"expires\" must be an ISO 8601 date and time, such as 2027-06-30T00:00:00Z")
        }
        guard let apps = root["apps"] as? [Any], apps.count <= 2000 else { throw Invalid("\"apps\" must be an array of at most 2000 entries") }
        var feeds: [String: UpdateSource] = [:], noSource: Set<String> = [], routes: [String: VendorPackageRoute] = [:]
        var seen: Set<String> = []
        for (index, raw) in apps.enumerated() {
            let place = "apps[\(index)]"
            guard let app = raw as? [String: Any] else { throw Invalid("\(place) must be an object") }
            try reject(app, allowed: ["bundleID", "note", "source", "noSource", "vendorPackage"], where: place)
            guard let bundleID = app["bundleID"] as? String, BundleIDSyntax.isValid(bundleID) else {
                throw Invalid("\(place): \"bundleID\" must be a bundle ID")
            }
            guard seen.insert(bundleID).inserted else { throw Invalid("\(place): duplicate bundleID \(bundleID)") }
            if let note = app["note"], !(note is String) { throw Invalid("\(place): \"note\" must be a string") }
            let source = app["source"], none = app["noSource"], package = app["vendorPackage"]
            guard source != nil || none != nil || package != nil else { throw Invalid("\(place): give \"source\", \"noSource\" or \"vendorPackage\"") }
            if let none {
                guard (none as? Bool) == true, source == nil, package == nil else {
                    throw Invalid("\(place): \"noSource\" must be true and stand alone")
                }
                noSource.insert(bundleID)
            }
            if let source { feeds[bundleID] = try decodeSource(source, place: place) }
            if let package { routes[bundleID] = try decodeRoute(package, bundleID: bundleID, place: place) }
        }
        return CuratedCatalogue(serial: serial, expires: expires, feeds: feeds, noSource: noSource, vendorPackages: routes)
    }

    private static func reject(_ dict: [String: Any], allowed: Set<String>, where place: String) throws {
        let unknown = Set(dict.keys).subtracting(allowed).sorted()
        if !unknown.isEmpty { throw Invalid("\(place): unknown key(s) \(unknown.map { "\"\($0)\"" }.joined(separator: ", "))") }
    }

    private static func httpsURL(_ value: Any?, _ place: String) throws -> URL {
        guard let text = value as? String, text.utf8.count <= 2048, let url = URL(string: text), url.isHTTPS,
              url.host?.isEmpty == false, url.user == nil, url.password == nil else {
            throw Invalid("\(place): must be an https URL")
        }
        return url
    }

    private static func decodeSource(_ raw: Any, place: String) throws -> UpdateSource {
        guard let source = raw as? [String: Any], source.count == 1, let (kind, value) = source.first else {
            throw Invalid("\(place).source: give exactly one of sparkle, electron, homebrewCask")
        }
        switch kind {
        case "sparkle": return .sparkle(feed: try httpsURL(value, "\(place).source.sparkle"))
        case "electron": return .electron(feed: try httpsURL(value, "\(place).source.electron"))
        case "homebrewCask":
            guard let token = value as? String, HomebrewResolver.isValidToken(token) else {
                throw Invalid("\(place).source.homebrewCask: not a cask token")
            }
            return .homebrewCask(token: token)
        default: throw Invalid("\(place).source: unknown kind \"\(kind)\"")
        }
    }

    /// The hard ceiling for any developer package, whatever an entry says.
    static let packageCeiling: Int64 = 2 * 1024 * 1024 * 1024

    private static func decodeRoute(_ raw: Any, bundleID: String, place: String) throws -> VendorPackageRoute {
        let at = "\(place).vendorPackage"
        guard let route = raw as? [String: Any] else { throw Invalid("\(at) must be an object") }
        try reject(route, allowed: ["url", "maxBytes", "installPath", "teamID"], where: at)
        let url = try httpsURL(route["url"], "\(at).url")
        guard let size = route["maxBytes"] as? Int, size > 0, Int64(size) <= packageCeiling else {
            throw Invalid("\(at).maxBytes must be between 1 and \(packageCeiling)")
        }
        guard let path = route["installPath"] as? String, path.hasPrefix("/Applications/"), path.hasSuffix(".app"),
              VendorPackageRoute.normalised(path) == path else {
            throw Invalid("\(at).installPath must be a plain path to an app in /Applications")
        }
        guard let team = route["teamID"] as? String, team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
            throw Invalid("\(at).teamID must be a 10-character Team ID")
        }
        return VendorPackageRoute(bundleID: bundleID, packageURL: url, maxBytes: Int64(size), installPath: path, teamID: team)
    }
}

/// Supplies the catalogue a check should use.
public protocol CuratedCatalogueProviding: Sendable {
    func catalogue() async -> CuratedCatalogue
}

/// The compiled-in baseline only: for tests and for anything that must not touch the network.
public struct BaselineCatalogueProvider: CuratedCatalogueProviding {
    public init() {}
    public func catalogue() async -> CuratedCatalogue { .baseline }
}

/// Downloads the signed catalogue at most once a day, keeps the last verified copy in the cache directory, and falls
/// back to that copy (or the baseline) when the network fails or a download does not verify. The cached copy is
/// verified again every time it is read, so a file changed on disk is never trusted.
public actor CuratedCatalogueProvider: CuratedCatalogueProviding {
    public static let ttl: TimeInterval = 24 * 60 * 60
    private let fetcher: any HTTPFetching
    private let dataFile: URL
    private let signatureFile: URL
    private let publicKey: String
    private let now: @Sendable () -> Date
    private var memo: (catalogue: CuratedCatalogue, at: Date)?

    public init(fetcher: any HTTPFetching, cacheDirectory: URL? = nil, publicKeyBase64: String = CuratedCatalogue.publicKeyBase64,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetcher = fetcher
        let directory: URL
        if let cacheDirectory { directory = cacheDirectory }
        else if RealStateTripwire.isActive {
            try? RealStateTripwire.check("default curated catalogue cache")
            directory = URL(fileURLWithPath: "/dev/null/patched-forbidden-cache", isDirectory: true)
        } else { directory = CaskIndexProvider.defaultCacheDirectory }
        dataFile = directory.appendingPathComponent("curated-catalogue.json")
        signatureFile = directory.appendingPathComponent("curated-catalogue.json.sig")
        publicKey = publicKeyBase64
        self.now = now
    }

    public func catalogue() async -> CuratedCatalogue {
        let time = now()
        if let memo, time.timeIntervalSince(memo.at) < Self.ttl, !Self.expired(memo.catalogue, at: time) { return memo.catalogue }
        let chosen = await load(at: time)
        memo = (chosen, time)
        CuratedCatalogue.activate(chosen)
        return chosen
    }

    static func expired(_ catalogue: CuratedCatalogue, at time: Date) -> Bool { catalogue.expires.map { $0 <= time } ?? false }

    private func cached(at time: Date) -> (catalogue: CuratedCatalogue, fresh: Bool)? {
        guard let data = try? BoundedFile.read(dataFile, maxBytes: CuratedCatalogue.maxBytes),
              let signature = try? BoundedFile.read(signatureFile, maxBytes: 1024),
              let catalogue = try? CuratedCatalogue.verified(data.data, signatureText: String(decoding: signature.data, as: UTF8.self),
                                                             now: time, publicKeyBase64: publicKey) else { return nil }
        return (catalogue, time.timeIntervalSince(data.modified) < Self.ttl)
    }

    private func load(at time: Date) async -> CuratedCatalogue {
        let cache = cached(at: time)
        if let cache, cache.fresh { return cache.catalogue }
        let fallback = cache?.catalogue ?? .baseline
        do {
            let data = try await fetcher.fetch(CuratedCatalogue.url, maxBytes: CuratedCatalogue.maxBytes)
            let signature = try await fetcher.fetch(CuratedCatalogue.signatureURL, maxBytes: 1024)
            let text = String(decoding: signature, as: UTF8.self)
            let fetched = try CuratedCatalogue.verified(data, signatureText: text, now: time, publicKeyBase64: publicKey)
            // Never go back to an older catalogue than one already accepted (a replayed, still unexpired file).
            guard fetched.serial >= (cache?.catalogue.serial ?? 0) else { return fallback }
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
