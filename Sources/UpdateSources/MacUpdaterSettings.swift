import Foundation

/// What MacUpdater 3 left on this Mac that Patched can use: the apps its user ignored, and the apps it found.
/// Read only, from two property lists in the user's own Library. MacUpdater need not be installed any more.
public struct MacUpdaterSettings: Sendable, Equatable {
    public struct App: Sendable, Equatable {
        public let path, name: String
        public let bundleID: String?
        public init(path: String, name: String, bundleID: String?) { self.path = path; self.name = name; self.bundleID = bundleID }
    }
    /// Apps ignored for good. MacUpdater names them by path. An app it only snoozed, until a date, is not one of them.
    public let ignoredPaths: [String]
    /// The apps it found, without the ignored ones, which it leaves out of its list.
    public let apps: [App]

    public init(ignoredPaths: [String], apps: [App]) { self.ignoredPaths = ignoredPaths; self.apps = apps }

    public static let bundleID = "com.corecode.MacUpdater"
    static let maxBytes = 32 * 1024 * 1024
    static let maxEntries = 20_000

    /// Where the two files are.
    public struct Files: Sendable {
        public let preferences, foundApps: URL
        public init(library: URL) {
            preferences = library.appendingPathComponent("Preferences/\(MacUpdaterSettings.bundleID).plist")
            foundApps = library.appendingPathComponent("Application Support/MacUpdater/savedAppInfo3.plist")
        }
        /// The user's own Library; nil under the test tripwire.
        public static func standard() -> Files? {
            RealStateTripwire.isActive ? nil : Files(library: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"))
        }
        /// Whether MacUpdater was used here. Opens neither file.
        public var exist: Bool { FileManager.default.fileExists(atPath: preferences.path) }
    }

    /// Entries in a form Patched doesn't know are left out. Throws when a file is there but isn't a property list of the
    /// right kind; a missing file is the same as an empty one.
    public static func load(_ files: Files) throws -> MacUpdaterSettings {
        let preferences = try propertyList(files.preferences, as: [String: Any].self) ?? [:]
        let snoozed = preferences["IgnoreAppsExpiryEntries"] as? [String: Any] ?? [:]
        let ignored = (preferences["IgnoreApps"] as? [Any] ?? []).prefix(maxEntries).compactMap { $0 as? String }
            .filter { $0.hasPrefix("/") && snoozed[$0] == nil }.map(plainPath)
        let found = try propertyList(files.foundApps, as: [Any].self) ?? []
        let apps: [App] = found.prefix(maxEntries).compactMap { entry in
            guard let entry = entry as? [String: Any], let path = entry["p"] as? String, path.hasPrefix("/") else { return nil }
            let name = (entry["n"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // MacUpdater adds a release channel to some IDs: "org.mozilla.firefox|mozilla-release|162.0.2".
            let bundleID = (entry["bid"] as? String)?.split(separator: "|", omittingEmptySubsequences: false).first.map(String.init)
            return App(path: plainPath(path), name: name ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                       bundleID: bundleID.flatMap { $0.isEmpty ? nil : $0 })
        }
        return MacUpdaterSettings(ignoredPaths: ignored, apps: apps)
    }

    private static func plainPath(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }

    private static func propertyList<T>(_ url: URL, as type: T.Type) throws -> T? {
        let data: Data
        do { data = try BoundedFile.read(url, maxBytes: maxBytes).data }
        catch let error as POSIXError where error.code == .ENOENT { return nil }
        guard let value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? T else { throw POSIXError(.EINVAL) }
        return value
    }
}
