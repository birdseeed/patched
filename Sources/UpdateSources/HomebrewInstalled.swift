import Foundation
import Darwin

// Which installed apps Homebrew put there. Read straight from Homebrew's own records on disk (its Caskroom); nothing
// here runs `brew`, changes anything or uses the network.

/// One cask Homebrew has recorded as installed.
public struct HomebrewCaskRecord: Sendable, Equatable {
    public let token: String
    /// The version Homebrew believes is installed, as the cask writes it ("1.2.3" or "1.2.3,456").
    public let version: String
    /// "homebrew/cask", or a third-party tap. nil when Homebrew kept no install receipt.
    public let tap: String?
    /// "/opt/homebrew" or "/usr/local".
    public let prefix: String
    /// Where the cask's apps are, for example "/Applications/Example.app".
    public let appPaths: [String]
    /// What uninstalling the recorded version would run (see `HomebrewArtifacts.kinds`). nil when there is no receipt.
    public let uninstallKinds: Set<String>?

    public init(token: String, version: String, tap: String?, prefix: String, appPaths: [String], uninstallKinds: Set<String>? = nil) {
        self.token = token; self.version = version; self.tap = tap; self.prefix = prefix
        self.appPaths = appPaths; self.uninstallKinds = uninstallKinds
    }
    public static let mainTap = "homebrew/cask"
    public var isFromMainTap: Bool { tap == Self.mainTap }
    /// What to call the cask on Homebrew's command line: the token, with its tap when that is not the main one.
    public var commandName: String {
        guard let tap, tap != Self.mainTap else { return token }
        return tap + "/" + token
    }
}

/// Reads the artifact lists Homebrew writes for a cask.
public enum HomebrewArtifacts {
    /// "app", "binary", "zap", "uninstall:quit", "uninstall:launchctl" and so on: one entry for each thing a cask does.
    /// Anything that is not in the expected form is "unknown", so a caller that allows only known kinds refuses it.
    public static func kinds(_ artifacts: Any?) -> Set<String>? {
        guard let artifacts = artifacts as? [Any] else { return nil }
        var kinds: Set<String> = []
        for item in artifacts {
            guard let artifact = item as? [String: Any] else { kinds.insert("unknown"); continue }
            for (kind, value) in artifact {
                // `brew info` adds where an artifact goes beside its own entry, for example "target": "/Applications/Example.app".
                if kind == "target", value is String, artifact.count > 1 { continue }
                guard kind == "uninstall" else { kinds.insert(kind); continue }
                guard let rules = value as? [[String: Any]] else { kinds.insert("unknown"); continue }
                for rule in rules { for key in rule.keys { kinds.insert("uninstall:" + key) } }
            }
        }
        return kinds
    }

    /// The file names a cask's `app` stanzas install, honouring `target:`.
    public static func appNames(_ artifacts: Any?) -> [String] {
        (artifacts as? [[String: Any]] ?? []).compactMap { artifact -> String? in
            guard let values = artifact["app"] as? [Any], let source = values.first as? String else { return nil }
            let target = values.dropFirst().compactMap { ($0 as? [String: Any])?["target"] as? String }.first
            return target ?? (source as NSString).lastPathComponent
        }
    }
}

/// Every cask Homebrew has recorded on this Mac, by the path of the app it installed.
public struct HomebrewInventory: Sendable, Equatable {
    public let records: [HomebrewCaskRecord]
    private let byPath: [String: HomebrewCaskRecord]
    public static let empty = HomebrewInventory(records: [])

    public init(records: [HomebrewCaskRecord]) {
        self.records = records
        var found: [String: HomebrewCaskRecord] = [:], disputed: Set<String> = []
        for record in records {
            for path in record.appPaths {
                if let other = found[path], other.token != record.token || other.prefix != record.prefix { disputed.insert(path) }
                found[path] = record
            }
        }
        // Two casks that claim one app: neither is evidence.
        for path in disputed { found[path] = nil }
        byPath = found
    }

    public func record(forAppAt path: String) -> HomebrewCaskRecord? { byPath[path] }

    /// Where Homebrew lives on Apple silicon and on Intel. Under the test tripwire nothing real is read.
    public static var systemPrefixes: [String] { RealStateTripwire.isActive ? [] : ["/opt/homebrew", "/usr/local"] }

    static let maxCasks = 4_000
    static let receiptBytes = 1 << 20

    public static func read(prefixes: [String] = systemPrefixes) -> HomebrewInventory {
        HomebrewInventory(records: prefixes.flatMap { prefix in
            names(in: prefix + "/Caskroom").prefix(maxCasks).compactMap { record(token: $0, prefix: prefix) }
        })
    }

    /// The record of one cask, or nil when Homebrew has none for it.
    public static func record(token: String, prefix: String) -> HomebrewCaskRecord? {
        let caskroom = prefix + "/Caskroom/" + token, metadata = caskroom + "/.metadata"
        // A renamed cask leaves a symlink under its old name.
        guard HomebrewResolver.isValidToken(token), isDirectory(caskroom), let version = installedVersion(token: token, metadata: metadata) else { return nil }
        let receipt = json(metadata + "/INSTALL_RECEIPT.json")
        let tap = ((receipt?["source"] as? [String: Any])?["tap"] as? String).flatMap { isValidTap($0) ? $0 : nil }
        var kinds = HomebrewArtifacts.kinds(receipt?["uninstall_artifacts"])
        if receipt?["uninstall_flight_blocks"] as? Bool == true { kinds?.insert("flight_block") }
        var paths = linkedApps(in: caskroom + "/" + version)
        if paths.isEmpty, let directory = appDirectory(json(metadata + "/config.json")) {
            paths = HomebrewArtifacts.appNames(receipt?["uninstall_artifacts"]).compactMap {
                $0.hasPrefix("/") ? $0 : ($0.contains("/") ? nil : directory + "/" + $0)
            }
        }
        return HomebrewCaskRecord(token: token, version: version, tap: tap, prefix: prefix,
                                  appPaths: Array(Set(paths)).sorted(), uninstallKinds: kinds)
    }

    /// Homebrew's own rule: `.metadata/<version>/<timestamp>/Casks/<token>.<json or rb>`, newest timestamp first.
    private static func installedVersion(token: String, metadata: String) -> String? {
        var newest: (timestamp: String, version: String)?
        for version in names(in: metadata) where isDirectory(metadata + "/" + version) {
            for timestamp in names(in: metadata + "/" + version) {
                let casks = metadata + "/" + version + "/" + timestamp + "/Casks"
                guard names(in: casks).contains(where: { $0.hasPrefix(token + ".") }) else { continue }
                if newest == nil || timestamp > newest!.timestamp { newest = (timestamp, version) }
            }
        }
        return newest?.version
    }

    /// After installing an app Homebrew leaves a symlink to it where the app was unpacked.
    private static func linkedApps(in staged: String) -> [String] {
        func links(_ folder: String) -> [String] {
            names(in: folder).filter { $0.lowercased().hasSuffix(".app") }.compactMap { name in
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: folder + "/" + name),
                      target.hasPrefix("/"), target.lowercased().hasSuffix(".app") else { return nil }
                // By name only: `standardizingPath` also drops a leading "/private", which the installer's paths keep.
                return VendorPackageRoute.normalised(target)
            }
        }
        let direct = links(staged)
        if !direct.isEmpty { return direct }
        // Some downloads hold the app one folder down.
        return names(in: staged).filter { !$0.lowercased().hasSuffix(".app") && isDirectory(staged + "/" + $0) }
            .flatMap { links(staged + "/" + $0) }
    }

    /// Where Homebrew put apps for this cask: an explicit choice, then the environment's, then the default.
    private static func appDirectory(_ config: [String: Any]?) -> String? {
        for scope in ["explicit", "env", "default"] {
            if let folder = (config?[scope] as? [String: Any])?["appdir"] as? String {
                let full = (folder as NSString).expandingTildeInPath
                return full.hasPrefix("/") ? VendorPackageRoute.normalised(full) : nil
            }
        }
        return "/Applications"
    }

    static func isValidTap(_ tap: String) -> Bool {
        tap.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$", options: .regularExpression) != nil
    }
    private static func names(in folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }
    private static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
    private static func json(_ path: String) -> [String: Any]? {
        guard let file = try? BoundedFile.read(URL(fileURLWithPath: path), maxBytes: receiptBytes) else { return nil }
        return (try? JSONSerialization.jsonObject(with: file.data)) as? [String: Any]
    }
}
