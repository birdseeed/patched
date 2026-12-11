import Foundation
import CryptoKit

/// Patched's signed list of app releases that fix a security problem, kept beside the curated catalogue
/// (`catalogue/security-fixes.json` and its `.sig`). An update listed here skips the wait before Update All and
/// automatic updates install new versions (`AppUpdateWait` in PatchedClient). It never changes what is installed or
/// how: every install still passes the usual checks.
///
/// It is a file of its own rather than a key in `catalogue.json` because Patched's catalogue decoder refuses unknown
/// keys: a new key there would make every copy of Patched released before this one reject the whole catalogue.
///
/// Only a list whose Ed25519 signature verifies with the release key, that has not expired, and whose serial is not
/// lower than the last one accepted is used. Its signatures cover `signingContext` and the bytes, so they can never
/// stand in for a catalogue or release signature, or the other way round.
public struct SecurityFixList: Sendable, Equatable {
    public static let maxBytes = 64 * 1024
    public static let url = URL(string: "https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/security-fixes.json")!
    public static let signatureURL = URL(string: "https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/security-fixes.json.sig")!
    public static let signingContext = Data("patched-security-fixes-v1\n".utf8)

    /// One app's security release: an update to `fixedIn` or later, from an installed version below it.
    public struct Fix: Sendable, Equatable {
        public let bundleID: String
        public let fixedIn: String
        public init(bundleID: String, fixedIn: String) { self.bundleID = bundleID; self.fixedIn = fixedIn }
    }

    /// 0 for the empty list Patched starts with; a downloaded list counts up from 1.
    public let serial: Int
    public let expires: Date?
    /// By bundle ID. An app may list more than one fixed version.
    public let fixes: [String: [String]]

    public init(serial: Int, expires: Date?, fixes: [Fix]) {
        self.serial = serial; self.expires = expires
        self.fixes = Dictionary(grouping: fixes, by: \.bundleID).mapValues { $0.map(\.fixedIn) }
    }

    public static let empty = SecurityFixList(serial: 0, expires: nil, fixes: [])

    /// Whether updating `bundleID` from `installed` to `offered` installs a listed fix: `offered` is at or above a
    /// listed version and `installed` is below it. An installed version that cannot be read counts as below.
    public func isSecurityFix(bundleID: String?, installed: String?, offered: String) -> Bool {
        guard let bundleID, let versions = fixes[bundleID] else { return false }
        return versions.contains { fixed in
            VersionComparator.compare(offered, fixed) != .orderedAscending
                && (installed.map { VersionComparator.compare($0, fixed) == .orderedAscending } ?? true)
        }
    }

    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
        init(_ message: String) { self.message = message }
    }

    /// The signature file is one line: a base64 64-byte Ed25519 signature, as
    /// `scripts/release-signing.swift sign-security-fixes` writes it.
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
                                publicKeyBase64: String = CuratedCatalogue.publicKeyBase64) throws -> SecurityFixList {
        guard verifySignature(data, signatureText: signatureText, publicKeyBase64: publicKeyBase64) else {
            throw Invalid("the signature does not verify")
        }
        let list = try decode(data)
        if let expires = list.expires, expires <= now { throw Invalid("expired") }
        return list
    }

    /// Strict: unknown keys, wrong types and duplicates are refused.
    /// `{"version":1,"serial":1,"expires":"2027-06-30T00:00:00Z","fixes":[{"bundleID":"…","fixedIn":"1.2.3","note":"…"}]}`
    public static func decode(_ data: Data) throws -> SecurityFixList {
        guard data.count <= maxBytes else { throw Invalid("larger than \(maxBytes) bytes") }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Invalid("not a JSON object") }
        try reject(root, allowed: ["version", "serial", "expires", "fixes"], where: "top level")
        guard root["version"] as? Int == 1 else { throw Invalid("\"version\" must be 1") }
        guard let serial = root["serial"] as? Int, serial >= 1 else { throw Invalid("\"serial\" must be a whole number of 1 or more") }
        guard let expiresText = root["expires"] as? String, let expires = ISO8601DateFormatter().date(from: expiresText) else {
            throw Invalid("\"expires\" must be an ISO 8601 date and time, such as 2027-06-30T00:00:00Z")
        }
        guard let entries = root["fixes"] as? [Any], entries.count <= 2000 else { throw Invalid("\"fixes\" must be an array of at most 2000 entries") }
        var fixes: [Fix] = []
        var seen: Set<[String]> = []
        for (index, raw) in entries.enumerated() {
            let place = "fixes[\(index)]"
            guard let entry = raw as? [String: Any] else { throw Invalid("\(place) must be an object") }
            try reject(entry, allowed: ["bundleID", "fixedIn", "note"], where: place)
            guard let bundleID = entry["bundleID"] as? String, BundleIDSyntax.isValid(bundleID) else {
                throw Invalid("\(place): \"bundleID\" must be a bundle ID")
            }
            guard let fixedIn = entry["fixedIn"] as? String, !fixedIn.isEmpty, fixedIn.utf8.count <= 64,
                  fixedIn.range(of: "^[0-9A-Za-z][0-9A-Za-z.\\-_+ ()]*$", options: .regularExpression) != nil else {
                throw Invalid("\(place): \"fixedIn\" must be a version such as 1.2.3")
            }
            if let note = entry["note"], !(note is String) { throw Invalid("\(place): \"note\" must be a string") }
            guard seen.insert([bundleID, fixedIn]).inserted else { throw Invalid("\(place): duplicate entry for \(bundleID) \(fixedIn)") }
            fixes.append(Fix(bundleID: bundleID, fixedIn: fixedIn))
        }
        return SecurityFixList(serial: serial, expires: expires, fixes: fixes)
    }

    private static func reject(_ dict: [String: Any], allowed: Set<String>, where place: String) throws {
        let unknown = Set(dict.keys).subtracting(allowed).sorted()
        if !unknown.isEmpty { throw Invalid("\(place): unknown key(s) \(unknown.map { "\"\($0)\"" }.joined(separator: ", "))") }
    }
}

/// Supplies the security fix list a check should use.
public protocol SecurityFixProviding: Sendable {
    func securityFixes() async -> SecurityFixList
}

/// Downloads the signed list at most every few hours, keeps the last verified copy in the cache directory, and falls
/// back to that copy (or the empty list) when the network fails or a download does not verify. The cached copy is
/// verified again every time it is read, so a file changed on disk is never trusted.
public actor SecurityFixProvider: SecurityFixProviding {
    /// Shorter than the catalogue's day: a fix matters most in the hours after it is listed.
    public static let ttl: TimeInterval = 3 * 60 * 60
    private let fetcher: any HTTPFetching
    private let dataFile: URL
    private let signatureFile: URL
    private let publicKey: String
    private let now: @Sendable () -> Date
    private var memo: (list: SecurityFixList, at: Date)?

    public init(fetcher: any HTTPFetching, cacheDirectory: URL? = nil, publicKeyBase64: String = CuratedCatalogue.publicKeyBase64,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fetcher = fetcher
        let directory: URL
        if let cacheDirectory { directory = cacheDirectory }
        else if RealStateTripwire.isActive {
            try? RealStateTripwire.check("default security fix list cache")
            directory = URL(fileURLWithPath: "/dev/null/patched-forbidden-cache", isDirectory: true)
        } else { directory = CaskIndexProvider.defaultCacheDirectory }
        dataFile = directory.appendingPathComponent("security-fixes.json")
        signatureFile = directory.appendingPathComponent("security-fixes.json.sig")
        publicKey = publicKeyBase64
        self.now = now
    }

    public func securityFixes() async -> SecurityFixList {
        let time = now()
        if let memo, time.timeIntervalSince(memo.at) < Self.ttl, !Self.expired(memo.list, at: time) { return memo.list }
        let chosen = await load(at: time)
        memo = (chosen, time)
        return chosen
    }

    static func expired(_ list: SecurityFixList, at time: Date) -> Bool { list.expires.map { $0 <= time } ?? false }

    private func cached(at time: Date) -> (list: SecurityFixList, fresh: Bool)? {
        guard let data = try? BoundedFile.read(dataFile, maxBytes: SecurityFixList.maxBytes),
              let signature = try? BoundedFile.read(signatureFile, maxBytes: 1024),
              let list = try? SecurityFixList.verified(data.data, signatureText: String(decoding: signature.data, as: UTF8.self),
                                                       now: time, publicKeyBase64: publicKey) else { return nil }
        return (list, time.timeIntervalSince(data.modified) < Self.ttl)
    }

    private func load(at time: Date) async -> SecurityFixList {
        let cache = cached(at: time)
        if let cache, cache.fresh { return cache.list }
        let fallback = cache?.list ?? .empty
        do {
            let data = try await fetcher.fetch(SecurityFixList.url, maxBytes: SecurityFixList.maxBytes)
            let signature = try await fetcher.fetch(SecurityFixList.signatureURL, maxBytes: 1024)
            let text = String(decoding: signature, as: UTF8.self)
            let fetched = try SecurityFixList.verified(data, signatureText: text, now: time, publicKeyBase64: publicKey)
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

/// A fixed list: for tests, and for anything that must not touch the network.
public struct StaticSecurityFixProvider: SecurityFixProviding {
    public let list: SecurityFixList
    public init(_ list: SecurityFixList = .empty) { self.list = list }
    public func securityFixes() async -> SecurityFixList { list }
}
