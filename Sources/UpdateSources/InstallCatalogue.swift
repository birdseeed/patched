import Foundation
import CryptoKit

/// Patched's signed, hand-picked list of well-known apps that people can install from the Catalogue screen
/// (`catalogue/install-catalogue.json`, its `.sig`, and `catalogue/icons/`).
///
/// With nothing installed yet there is no app to compare a download with, so each entry names the developer's Apple
/// Team ID and the app's bundle ID, read from the real app by `scripts/record-install-catalogue.sh`. A download signed
/// by anyone else is refused, however it was served.
///
/// It is a file of its own because Patched's catalogue decoder refuses keys it does not know. The rules are the same:
/// an Ed25519 signature by the release key over `signingContext` and the bytes, an expiry date, and a serial that never
/// goes down. There is no built-in copy: installing needs the network anyway.
public struct InstallCatalogue: Sendable, Equatable {
    public static let maxBytes = 256 * 1024
    public static let maxApps = 500
    public static let maxIconBytes = 128 * 1024
    static let base = "https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/"
    public static let url = URL(string: base + "install-catalogue.json")!
    public static let signatureURL = URL(string: base + "install-catalogue.json.sig")!
    public static let signingContext = Data("patched-install-catalogue-v1\n".utf8)

    public struct App: Sendable, Equatable {
        public let name: String
        public let bundleID: String
        /// The developer's Apple Team ID. The download must be signed by it.
        public let teamID: String
        public let category: String
        /// By language: always "en", and "zh-Hans" where there is one.
        public let descriptions: [String: String]
        /// Homebrew, Sparkle or GitHub.
        public let source: UpdateSource
        /// SHA-256 of the icon, lower-case hex.
        public let iconSHA256: String?
        /// Set for an app its developer offers only as an installer package: the name the package gives it in /Applications.
        public let packageApp: String?
        /// With `packageApp`, for a package that doesn't name the app it installs (Zoom's): the identifier of the part that
        /// does, whose version is the app's.
        public let packageID: String?

        public var iconURL: URL { URL(string: InstallCatalogue.base + "icons/" + bundleID + ".png")! }
        public func description(language: String) -> String { descriptions[language] ?? descriptions["en"] ?? "" }
    }

    public let serial: Int
    public let expires: Date
    public let apps: [App]

    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
        init(_ message: String) { self.message = message }
    }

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
                                publicKeyBase64: String = CuratedCatalogue.publicKeyBase64) throws -> InstallCatalogue {
        guard verifySignature(data, signatureText: signatureText, publicKeyBase64: publicKeyBase64) else {
            throw Invalid("the signature does not verify")
        }
        let catalogue = try decode(data)
        guard catalogue.expires > now else { throw Invalid("expired") }
        return catalogue
    }

    /// Strict: unknown keys, wrong types and duplicates are refused.
    /// `{"version":1,"serial":1,"expires":"2027-06-30T00:00:00Z","apps":[{"name":"…","bundleID":"…","teamID":"…","category":"…",
    ///   "description":{"en":"…","zh-Hans":"…"},"source":{"homebrewCask":"…"},"icon":"<sha256>"}]}`
    /// An app that comes as an installer package also has `"packageApp":"Example.app"` and, where its package doesn't name the
    /// app's bundle ID, `"packageID":"com.example.pkg"`.
    public static func decode(_ data: Data) throws -> InstallCatalogue {
        guard data.count <= maxBytes else { throw Invalid("larger than \(maxBytes) bytes") }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Invalid("not a JSON object") }
        try reject(root, allowed: ["version", "serial", "expires", "apps"], where: "top level")
        guard root["version"] as? Int == 1 else { throw Invalid("\"version\" must be 1") }
        guard let serial = root["serial"] as? Int, serial >= 1 else { throw Invalid("\"serial\" must be a whole number of 1 or more") }
        guard let expiresText = root["expires"] as? String, let expires = ISO8601DateFormatter().date(from: expiresText) else {
            throw Invalid("\"expires\" must be an ISO 8601 date and time, such as 2027-06-30T00:00:00Z")
        }
        guard let raw = root["apps"] as? [Any], raw.count <= maxApps else { throw Invalid("\"apps\" must be an array of at most \(maxApps) entries") }
        var seen: Set<String> = []
        let apps = try raw.enumerated().map { index, element in
            let app = try decodeApp(element, place: "apps[\(index)]")
            guard seen.insert(app.bundleID.lowercased()).inserted else { throw Invalid("apps[\(index)]: duplicate bundleID \(app.bundleID)") }
            return app
        }
        return InstallCatalogue(serial: serial, expires: expires, apps: apps)
    }

    private static func decodeApp(_ raw: Any, place: String) throws -> App {
        guard let app = raw as? [String: Any] else { throw Invalid("\(place) must be an object") }
        try reject(app, allowed: ["name", "bundleID", "teamID", "category", "description", "source", "icon", "packageApp", "packageID", "note"], where: place)
        func text(_ value: Any?, _ key: String, limit: Int) throws -> String {
            guard let value = value as? String, !value.isEmpty, value.utf8.count <= limit,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else {
                throw Invalid("\(place): \"\(key)\" must be one line of text, at most \(limit) bytes")
            }
            return value
        }
        guard let bundleID = app["bundleID"] as? String, bundleID.utf8.count <= 255, BundleIDSyntax.isValid(bundleID) else {
            throw Invalid("\(place): \"bundleID\" must be a bundle ID")
        }
        guard let teamID = app["teamID"] as? String, teamID.range(of: "^[A-Z0-9]{10}\\z", options: .regularExpression) != nil else {
            throw Invalid("\(place): \"teamID\" must be an Apple Team ID")
        }
        guard let descriptions = app["description"] as? [String: Any], descriptions["en"] != nil else {
            throw Invalid("\(place): \"description\" must hold \"en\"")
        }
        try reject(descriptions, allowed: ["en", "zh-Hans"], where: "\(place).description")
        var icon: String?
        if let value = app["icon"] {
            guard let hex = value as? String, hex.range(of: "^[0-9a-f]{64}\\z", options: .regularExpression) != nil else {
                throw Invalid("\(place): \"icon\" must be a SHA-256 in lower-case hex")
            }
            icon = hex
        }
        var packageApp: String?
        if let value = app["packageApp"] {
            guard let name = value as? String, name.range(of: "^[^./:\\p{Cc}][^/:\\p{Cc}]{0,250}\\.app\\z", options: .regularExpression) != nil else {
                throw Invalid("\(place): \"packageApp\" must be an app's file name, such as Example.app")
            }
            packageApp = name
        }
        var packageID: String?
        if let value = app["packageID"] {
            guard packageApp != nil, let id = value as? String, id.utf8.count <= 255, BundleIDSyntax.isValid(id) else {
                throw Invalid("\(place): \"packageID\" must be a package identifier, given with \"packageApp\"")
            }
            packageID = id
        }
        if let note = app["note"], !(note is String) { throw Invalid("\(place): \"note\" must be a string") }
        return App(name: try text(app["name"], "name", limit: 128), bundleID: bundleID, teamID: teamID,
                   category: try text(app["category"], "category", limit: 64),
                   descriptions: try descriptions.reduce(into: [:]) { $0[$1.key] = try text($1.value, "description", limit: 512) },
                   source: try decodeSource(app["source"], place: place), iconSHA256: icon, packageApp: packageApp, packageID: packageID)
    }

    private static func decodeSource(_ raw: Any?, place: String) throws -> UpdateSource {
        guard let source = raw as? [String: Any] else { throw Invalid("\(place): \"source\" must be an object") }
        try reject(source, allowed: ["homebrewCask", "sparkle", "github", "assetPrefix"], where: "\(place).source")
        let prefix = source["assetPrefix"]
        let kinds = source.keys.filter { $0 != "assetPrefix" }
        guard kinds.count == 1, let kind = kinds.first, let value = source[kind] as? String, prefix == nil || kind == "github" else {
            throw Invalid("\(place).source: give exactly one of homebrewCask, sparkle, github")
        }
        switch kind {
        case "homebrewCask":
            guard HomebrewResolver.isValidToken(value) else { throw Invalid("\(place).source.homebrewCask: not a cask token") }
            return .homebrewCask(token: value)
        case "sparkle":
            guard value.utf8.count <= 2048, let url = URL(string: value), url.isHTTPS, url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else { throw Invalid("\(place).source.sparkle: must be an https URL") }
            return .sparkle(feed: url)
        default:
            guard let repository = GitHubRepository(value) else { throw Invalid("\(place).source.github: must be written owner/name") }
            guard let prefix else { return .githubRelease(repository: repository) }
            guard let prefix = prefix as? String, prefix.range(of: "^[A-Za-z0-9][A-Za-z0-9._+-]{0,99}\\z", options: .regularExpression) != nil else {
                throw Invalid("\(place).source.assetPrefix: must be the start of a file name")
            }
            return .githubRelease(repository: repository, assetPrefix: prefix)
        }
    }

    private static func reject(_ dict: [String: Any], allowed: Set<String>, where place: String) throws {
        let unknown = Set(dict.keys).subtracting(allowed).sorted()
        if !unknown.isEmpty { throw Invalid("\(place): unknown key(s) \(unknown.map { "\"\($0)\"" }.joined(separator: ", "))") }
    }
}

/// The list exactly as it was signed, for the admin helper, which checks the signature again itself.
public struct SignedInstallCatalogue: Sendable, Equatable {
    public let data: Data
    public let signatureText: String
    public init(data: Data, signatureText: String) { self.data = data; self.signatureText = signatureText }

    public func verified(now: Date, publicKeyBase64: String = CuratedCatalogue.publicKeyBase64) throws -> InstallCatalogue {
        try InstallCatalogue.verified(data, signatureText: signatureText, now: now, publicKeyBase64: publicKeyBase64)
    }
}

/// Supplies the install catalogue and its icons to the Catalogue screen.
public protocol InstallCatalogueProviding: Sendable {
    /// The list, or nil when none has been verified yet. The network is used only when `fetching` is true.
    func catalogue(fetching: Bool) async -> InstallCatalogue?
    /// The app's icon as PNG, or nil. It is downloaded once and kept.
    func icon(for app: InstallCatalogue.App) async -> Data?
    /// The bytes and signature of the list in use, or nil.
    func signedList() async -> SignedInstallCatalogue?
}

extension InstallCatalogueProviding {
    /// The signed list, when it gives the package identifier of `bundleID`: the admin helper needs it to update an app
    /// whose package names only itself. nil for every other app, whose package says enough.
    public func signedList(identifyingPackageOf bundleID: String, fetching: Bool) async -> SignedInstallCatalogue? {
        guard let list = await catalogue(fetching: fetching),
              list.apps.contains(where: { $0.bundleID == bundleID && $0.packageID != nil }) else { return nil }
        return await signedList()
    }
}

/// Downloads the signed list at most once a day, and only while the screen is in use or a package app is being updated
/// through the helper. It keeps the last verified copy in
/// the cache directory, verifies it again whenever it is read, and falls back to it when a download fails.
public actor InstallCatalogueProvider: InstallCatalogueProviding {
    public static let ttl: TimeInterval = 24 * 60 * 60
    private let fetcher: any HTTPFetching
    private let cacheDirectory: URL?
    private let publicKey: String
    private let now: @Sendable () -> Date
    private var memo: (catalogue: InstallCatalogue, signed: SignedInstallCatalogue, at: Date)?
    /// Resolved on first use, never when the app's session is built.
    private lazy var directory: URL = {
        if let cacheDirectory { return cacheDirectory }
        guard RealStateTripwire.isActive else { return CaskIndexProvider.defaultCacheDirectory }
        try? RealStateTripwire.check("default install catalogue cache")
        return URL(fileURLWithPath: "/dev/null/patched-forbidden-cache", isDirectory: true)
    }()

    public init(fetcher: any HTTPFetching, cacheDirectory: URL? = nil, publicKeyBase64: String = CuratedCatalogue.publicKeyBase64,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetcher = fetcher
        self.cacheDirectory = cacheDirectory
        publicKey = publicKeyBase64
        self.now = now
    }

    private var dataFile: URL { directory.appendingPathComponent("install-catalogue.json") }
    private var signatureFile: URL { directory.appendingPathComponent("install-catalogue.json.sig") }

    public func catalogue(fetching: Bool) async -> InstallCatalogue? {
        let time = now()
        if memo == nil { memo = cached(at: time) }
        if let known = memo, known.catalogue.expires <= time { memo = nil }
        if let memo, !fetching || (0..<Self.ttl).contains(time.timeIntervalSince(memo.at)) { return memo.catalogue }
        guard fetching else { return nil }
        do {
            let data = try await fetcher.fetch(InstallCatalogue.url, maxBytes: InstallCatalogue.maxBytes)
            let signature = try await fetcher.fetch(InstallCatalogue.signatureURL, maxBytes: 1024)
            let signed = SignedInstallCatalogue(data: data, signatureText: String(decoding: signature, as: UTF8.self))
            let fetched = try signed.verified(now: time, publicKeyBase64: publicKey)
            // Never go back to an older list than one already accepted (a replayed, still unexpired file).
            guard fetched.serial >= (memo?.catalogue.serial ?? 0) else { return memo?.catalogue }
            store(data, in: dataFile)
            store(signature, in: signatureFile)
            memo = (fetched, signed, time)
        } catch {
            // The last verified copy, when there is one, is still good.
        }
        return memo?.catalogue
    }

    public func signedList() async -> SignedInstallCatalogue? {
        _ = await catalogue(fetching: false)
        return memo?.signed
    }

    private func cached(at time: Date) -> (catalogue: InstallCatalogue, signed: SignedInstallCatalogue, at: Date)? {
        guard let data = try? BoundedFile.read(dataFile, maxBytes: InstallCatalogue.maxBytes),
              let signature = try? BoundedFile.read(signatureFile, maxBytes: 1024) else { return nil }
        let signed = SignedInstallCatalogue(data: data.data, signatureText: String(decoding: signature.data, as: UTF8.self))
        guard let catalogue = try? signed.verified(now: time, publicKeyBase64: publicKey) else { return nil }
        return (catalogue, signed, data.modified)
    }

    /// The signed list gives the icon's digest, so the file that comes back must be that very picture.
    public func icon(for app: InstallCatalogue.App) async -> Data? {
        guard let wanted = app.iconSHA256 else { return nil }
        func matches(_ data: Data) -> Bool { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == wanted }
        let file = directory.appendingPathComponent("catalogue-icons", isDirectory: true).appendingPathComponent(wanted + ".png")
        if let kept = try? BoundedFile.read(file, maxBytes: InstallCatalogue.maxIconBytes).data, matches(kept) { return kept }
        guard let data = try? await fetcher.fetch(app.iconURL, maxBytes: InstallCatalogue.maxIconBytes), matches(data) else { return nil }
        store(data, in: file)
        return data
    }

    private func store(_ data: Data, in file: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
