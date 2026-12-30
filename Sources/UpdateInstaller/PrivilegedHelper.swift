import Foundation
import Darwin
import Security
import ServiceManagement
import UpdateSources

// The privileged helper (PLAN.md Phase 4, THREAT-MODEL.md "Privileged helper"): an on-demand launch daemon inside
// Patched.app, registered with SMAppService, that replaces apps in /Applications which Patched cannot replace as the
// user, and installs developer packages for them, without a password prompt for each update.
//
// What the helper trusts from Patched: nothing but two paths per request (and, to go back a version, an administrator's
// approval that it checks with macOS). Everything else it works out itself:
// - Only a process signed by the helper's own Developer ID team, as Patched's app or CLI, can connect
//   (checked by the system on the connection's audit token).
// - The app to update must already be in /Applications, signed with a Developer ID by some team, and not from the
//   Mac App Store. That team and bundle ID are the pins, read by the helper from the installed app.
// - The helper copies the update into a folder only root can write, then checks its own copy: Developer ID
//   signature from the same team, same bundle ID, notarised (Gatekeeper), strictly newer. Packages: Developer ID
//   Installer from the same team, notarised, and never an older version of the app.
// - No shell, no commands from the request, nothing outside /Applications, and no downgrades, except putting back the
//   exact version it replaced itself, once an administrator has approved that (HelperRollback.swift).
// - A new app is installed only from its developer's package, only when Patched's signed install catalogue names it, and
//   once an administrator has approved that (PackageFirstInstall.swift).
// - To uninstall an app it only gives it to the person, once an administrator has approved that. It deletes nothing
//   (AppUninstall.swift).

/// Names shared by the app, the CLI and the helper.
public enum PrivilegedHelperIdentity {
    /// launchd label and Mach service name.
    public static let label = "im.patched.helper"
    /// In Patched.app/Contents/Library/LaunchDaemons.
    public static let plistName = "im.patched.helper.plist"
    /// The helper's code signing identifier.
    public static let helperIdentifier = "im.patched.helper"
    /// Patched's app and its command line tool: the only clients.
    public static let clientIdentifiers = ["im.patched.app", "im.patched.cli"]
    /// Bumped when the XPC interface changes; a mismatch is "helper unavailable", never a guess.
    /// 0.7.0 ships 2, without the roll back request. 0.7.1 ships 3, without the uninstall request.
    public static let protocolVersion = 4

    /// Developer ID Application leaf and Developer ID intermediate (Apple's OIDs), so a Mac App Store or Apple
    /// Development certificate from the same team never matches.
    static let developerIDMarkers = "certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    /// What a client must satisfy for the helper to accept its connection.
    public static func clientRequirement(team: String) throws -> String {
        guard TeamIdentifier.isValid(team) else { throw InstallRefusal.cannotPinIdentity("Team ID \"\(team)\" is not valid") }
        let identifiers = clientIdentifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "anchor apple generic and (\(identifiers)) and certificate leaf[subject.OU] = \"\(team)\" and \(developerIDMarkers)"
    }

    /// What the helper must satisfy for Patched to send it anything.
    public static func helperRequirement(team: String) throws -> String {
        guard TeamIdentifier.isValid(team) else { throw InstallRefusal.cannotPinIdentity("Team ID \"\(team)\" is not valid") }
        return "anchor apple generic and identifier \"\(helperIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\" and \(developerIDMarkers)"
    }

    /// The running process's own Team ID (dynamic code), or nil for unsigned and ad-hoc builds, which therefore
    /// never use or serve the helper.
    public static func ownTeamID() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(unsafeBitCast(me, to: SecStaticCode.self), SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &info) == errSecSuccess,
              let dictionary = info as? [String: Any], let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
              TeamIdentifier.isValid(team) else { return nil }
        return team
    }
}

/// The XPC interface. Replies carry nil for success, or "code<TAB>message" for a refusal.
@objc public protocol PatchedHelperProtocol: Sendable {
    /// The helper's protocol version and its CFBundleShortVersionString-style build string.
    func hello(reply: @escaping @Sendable (Int, String) -> Void)
    /// Replaces the app at `target` (in /Applications) with a copy of the bundle at `staged`, after the helper's own
    /// checks of its copy. The staged bundle is not moved or changed; the caller removes it.
    func replaceApplication(at target: String, withStagedBundleAt staged: String, reply: @escaping @Sendable (String?) -> Void)
    /// Installs a copy of the flat package at `package` with Apple's `installer`, for the app at `target`.
    func installPackage(at package: String, forApplicationAt target: String, reply: @escaping @Sendable (String?) -> Void)
    /// The same, for a package that doesn't name the app (Zoom's). `list` and `signature` are Patched's signed install
    /// catalogue, which the helper checks itself before it takes the package's identifier from it.
    func installPackage(at package: String, forApplicationAt target: String, list: Data, signature: String,
                        reply: @escaping @Sendable (String?) -> Void)
    /// Puts back the version the helper itself last replaced at `target`, from the copy at `staged`. `grant` is the
    /// external form of an authorization that an administrator approved.
    func rollBackApplication(at target: String, toBundleAt staged: String, grant: Data, reply: @escaping @Sendable (String?) -> Void)
    /// Installs an app that isn't there yet from its developer's package (PackageFirstInstall.swift). `list` and `signature`
    /// are Patched's signed install catalogue, which the helper checks itself; `grant` is as for a roll back.
    func installCatalogueApp(_ bundleID: String, fromPackageAt package: String, list: Data, signature: String, grant: Data,
                             reply: @escaping @Sendable (String?) -> Void)
    /// Replaces the Mac App Store copy at `target` with its developer's own version, for the few apps on the helper's
    /// own list (AppStoreSwap.swift).
    func replaceAppStoreApplication(at target: String, withStagedBundleAt staged: String, reply: @escaping @Sendable (String?) -> Void)
    /// Undoes the replacement above, straight after it, when the new app failed Patched's checks.
    func restoreAppStoreApplication(at target: String, toBundleAt staged: String, reply: @escaping @Sendable (String?) -> Void)
    /// Puts the caller's own copy of the app at `target` in its place, which they then move to their Bin
    /// (AppUninstall.swift). `grant` is as for a roll back.
    func releaseApplication(at target: String, bundleID: String, grant: Data, reply: @escaping @Sendable (String?) -> Void)
}

/// Rules the helper applies to the paths in a request. Pure, so checks run them without root.
public enum HelperPolicy {
    public static let applicationsRoot = "/Applications"
    /// A package or staged bundle copied into the helper's folder may be at most this big.
    public static let maxPackageBytes: Int64 = 4 * 1024 * 1024 * 1024
    /// How long the helper will put back a version it has just replaced (the caller's restore after a failed check).
    public static let restoreWindow: TimeInterval = 60 * 60

    /// "/Applications/Name.app" or "/Applications/Folder/Name.app", written exactly so: absolute, no `//`, `.` or
    /// `..`, no hidden components. Symlinks are checked separately against the disk.
    public static func checkTarget(_ path: String) throws {
        let parts = try components(path, what: "app")
        guard parts.count == 2 || parts.count == 3, parts[0] == "Applications" else {
            throw InstallRefusal.unsafePath("\(path) is not an app in /Applications")
        }
        guard let last = parts.last, last.lowercased().hasSuffix(".app"), last.count > 4 else {
            throw InstallRefusal.unsafePath("\(path) is not an .app bundle")
        }
        if parts.count == 3, parts[1].lowercased().hasSuffix(".app") {
            throw InstallRefusal.unsafePath("\(path) is inside another app")
        }
    }

    /// An absolute, plainly written path ending in `suffix`, outside /Applications, /System and /Library.
    public static func checkSource(_ path: String, suffix: String) throws {
        let parts = try components(path, what: "source", allowHidden: true)
        guard let last = parts.last, last.lowercased().hasSuffix(suffix), last.count > suffix.count else {
            throw InstallRefusal.unsafePath("\(path) does not end in \(suffix)")
        }
        guard !["Applications", "System", "Library", "bin", "sbin", "usr", "private", "etc", "var"].contains(parts[0]) else {
            throw InstallRefusal.unsafePath("\(path) is not in a user's folder")
        }
    }

    /// Patched's own staging folders are hidden (`.mac-updater-…`), so only targets refuse hidden components.
    static func components(_ path: String, what: String, allowHidden: Bool = false) throws -> [Substring] {
        guard path.hasPrefix("/"), !path.contains("//"), !path.hasSuffix("/"), path.utf8.count <= 1024,
              !path.contains("\0"), !path.contains("\n") else {
            throw InstallRefusal.unsafePath("the \(what) path is not a plain absolute path")
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        for part in parts where part.isEmpty || part == "." || part == ".." || (!allowHidden && part.hasPrefix(".")) {
            throw InstallRefusal.unsafePath("the \(what) path has a hidden, empty, . or .. component")
        }
        return Array(parts)
    }

    /// Strictly newer: a newer CFBundleShortVersionString, or the same one with a newer CFBundleVersion.
    public static func isUpgrade(newShort: String?, newBuild: String?, oldShort: String?, oldBuild: String?) -> Bool {
        let short = compare(newShort, oldShort)
        if short != .orderedSame { return short == .orderedDescending }
        return compare(newBuild, oldBuild) == .orderedDescending
    }

    /// The versions a package is judged by for the downgrade check. The app's own versions
    /// (`CFBundleShortVersionString` from a `<bundle>` in the Distribution or a component's PackageInfo) when the
    /// package gives any, because those are what lands on disk. Only without them, the package's own version
    /// (`<pkg-ref version>`), which some developers leave at a fixed label such as "1.0" (UniFi Endpoint).
    public static func versionsToCheck(distribution: PackageDistribution.Versions, components: [String]) -> [String] {
        let apps = distribution.bundles + components
        return apps.isEmpty ? distribution.packageRefs : apps
    }

    /// A version the package installs must not be older than the installed app's.
    public static func isDowngrade(packageVersion: String, installedShort: String?) -> Bool {
        guard let installedShort, !installedShort.isEmpty else { return false }
        return VersionComparator.compare(packageVersion, installedShort) == .orderedAscending
    }

    static func compare(_ a: String?, _ b: String?) -> ComparisonResult {
        switch (a?.isEmpty == false ? a : nil, b?.isEmpty == false ? b : nil) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedAscending
        case (_, nil): return .orderedDescending
        case let (x?, y?): return VersionComparator.compare(x, y)
        }
    }

    /// A helper reply: nil for success, else "code<TAB>message" (code is an InstallRefusal code).
    public static func reply(_ error: Error) -> String {
        if let refusal = error as? InstallRefusal { return refusal.code + "\t" + String(refusal.message.prefix(600)) }
        return "privileged_replace_failed\t" + String("\(error)".prefix(600))
    }

    /// The refusal a helper reply stands for. Codes it does not know become `fallback`.
    public static func refusal(fromReply reply: String, fallback: (String) -> InstallRefusal) -> InstallRefusal {
        let parts = reply.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        let code = String(parts[0]), message = parts.count > 1 ? String(parts[1]) : ""
        let text = "the admin helper refused: " + message
        switch code {
        case "signature_invalid": return .signatureInvalid(text)
        case "notarisation_rejected": return .notarisationRejected(text)
        case "not_newer": return .notNewer(text)
        case "unsafe_path": return .unsafePath(text)
        case "package_signature_invalid": return .packageSignatureInvalid(text)
        case "package_malformed": return .packageMalformed(text)
        case "package_version_mismatch": return .packageVersionMismatch(text)
        case "version_mismatch": return .versionMismatch(text)
        case "busy": return .busy(text)
        case "admin_denied": return .adminDenied(text)
        case "rollback_not_recorded": return .rollbackNotRecorded(text)
        case "unresolved": return .unresolved(text)
        case "app_store_swap_not_offered": return .appStoreSwap(.notOffered, text)
        case "app_store_swap_older": return .appStoreSwap(.older, text)
        default: return fallback(text)
        }
    }
}

// MARK: Turning the helper on and off

/// The helper's registration with macOS (SMAppService), behind a seam so checks never touch the real one.
public protocol PrivilegedHelperRegistering: Sendable {
    var status: PrivilegedHelperStatus { get }
    func register() throws
    func unregister() async throws
    func openLoginItemsSettings()
}

public enum PrivilegedHelperStatus: String, Equatable, Sendable {
    /// Registered and allowed: it runs on demand.
    case enabled
    /// Registered; an administrator still has to switch it on in System Settings > General > Login Items.
    case requiresApproval
    case notRegistered
    /// This copy cannot have one: not the installed, Developer ID signed Patched.app (a dev build, or the CLI).
    case unavailable
}

public struct SystemPrivilegedHelperRegistration: PrivilegedHelperRegistering {
    public init() {}

    /// Only a Developer ID build running from an .app can register a daemon that macOS will run.
    static var canHaveHelper: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier == "im.patched.app"
            && PrivilegedHelperIdentity.ownTeamID() != nil && !RealStateTripwire.isActive
    }

    private var service: SMAppService { SMAppService.daemon(plistName: PrivilegedHelperIdentity.plistName) }

    public var status: PrivilegedHelperStatus {
        guard Self.canHaveHelper else { return .unavailable }
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/" + PrivilegedHelperIdentity.plistName)
        return Self.status(service.status, plistInBundle: FileManager.default.fileExists(atPath: plist.path))
    }

    /// macOS reports a daemon that was never registered as `.notFound` (it has no Login Items record yet), not
    /// `.notRegistered`. With the plist in the bundle that means "register it"; without, this copy has no helper.
    public static func status(_ status: SMAppService.Status, plistInBundle: Bool) -> PrivilegedHelperStatus {
        switch status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return plistInBundle ? .notRegistered : .unavailable
        @unknown default: return .unavailable
        }
    }

    public func register() throws {
        guard Self.canHaveHelper else { return }
        try service.register()
    }

    public func unregister() async throws {
        guard Self.canHaveHelper else { return }
        try await service.unregister()
    }

    public func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// Whether the helper is wanted: the user's switch (on unless they turned it off) and the organisation's managed
/// `AdminHelperEnabled`, which wins and locks the switch.
public struct PrivilegedHelperPreference: Sendable, Equatable {
    public static let managedKey = "AdminHelperEnabled"
    /// The user's own switch, in Patched's defaults. Absent means on: the helper is opt-out.
    public static let userKey = "AdminHelperEnabled"
    public let wanted: Bool
    public let locked: Bool

    public init(wanted: Bool, locked: Bool) {
        self.wanted = wanted
        self.locked = locked
    }

    public static func read(managed: ManagedPreferences = ManagedPreferences(), defaults: UserDefaults = .standard) -> Self {
        if case .value(let forced) = managed.bool(managedKey) { return Self(wanted: forced, locked: true) }
        return Self(wanted: defaults.object(forKey: userKey) as? Bool ?? true, locked: false)
    }
}

// MARK: Talking to the helper

/// The helper as the installer uses it. `isActive` is read at the moment of use, so an approval in System
/// Settings takes effect without restarting Patched.
public protocol PrivilegedHelperServing: Sendable {
    /// Registered, approved, wanted, and this process is signed so the helper would accept it.
    var isActive: Bool { get }
    func replaceApplication(at target: String, withStagedBundleAt staged: String) async throws
    /// `list` only for an app whose package the install catalogue identifies (`InstallCatalogueProviding.signedList(identifyingPackageOf:)`).
    func installPackage(at package: String, forApplicationAt target: String, list: SignedInstallCatalogue?) async throws
    func rollBackApplication(at target: String, toBundleAt staged: String, grant: Data) async throws
    func installCatalogueApp(_ bundleID: String, fromPackageAt package: String, list: SignedInstallCatalogue, grant: Data) async throws
    func replaceAppStoreApplication(at target: String, withStagedBundleAt staged: String) async throws
    func restoreAppStoreApplication(at target: String, toBundleAt staged: String) async throws
    func releaseApplication(at target: String, bundleID: String, grant: Data) async throws
}

public final class XPCPrivilegedHelper: PrivilegedHelperServing, @unchecked Sendable {
    let registration: any PrivilegedHelperRegistering
    let preference: @Sendable () -> PrivilegedHelperPreference
    /// The longest a package install may take before Patched stops waiting (the helper carries on and the result
    /// is judged from the disk, as for Apple's Installer).
    let packageTimeout: TimeInterval

    public init(registration: any PrivilegedHelperRegistering = SystemPrivilegedHelperRegistration(),
                preference: @escaping @Sendable () -> PrivilegedHelperPreference = { PrivilegedHelperPreference.read() },
                packageTimeout: TimeInterval = 45 * 60) {
        self.registration = registration; self.preference = preference; self.packageTimeout = packageTimeout
    }

    private let cacheLock = NSLock()
    private var cached: (value: Bool, at: Date)?

    /// Read from macOS at most every few seconds: a check asks once per app.
    public var isActive: Bool {
        if let cached = cacheLock.withLock({ cached }), Date().timeIntervalSince(cached.at) < 5 { return cached.value }
        let value = PrivilegedHelperIdentity.ownTeamID() != nil && !RealStateTripwire.isActive
            && preference().wanted && registration.status == .enabled
        cacheLock.withLock { cached = (value, Date()) }
        return value
    }

    public func replaceApplication(at target: String, withStagedBundleAt staged: String) async throws {
        let reply = try await call(timeout: 30 * 60) { proxy, done in
            proxy.replaceApplication(at: target, withStagedBundleAt: staged, reply: done)
        }
        if let reply { throw HelperPolicy.refusal(fromReply: reply) { .privilegedReplaceFailed($0) } }
    }

    public func installPackage(at package: String, forApplicationAt target: String, list: SignedInstallCatalogue?) async throws {
        let reply = try await call(timeout: packageTimeout) { proxy, done in
            if let list {
                proxy.installPackage(at: package, forApplicationAt: target, list: list.data, signature: list.signatureText, reply: done)
            } else {
                proxy.installPackage(at: package, forApplicationAt: target, reply: done)
            }
        }
        if let reply { throw HelperPolicy.refusal(fromReply: reply) { .installerFailed($0) } }
    }

    public func rollBackApplication(at target: String, toBundleAt staged: String, grant: Data) async throws {
        let reply = try await call(timeout: 30 * 60) { proxy, done in
            proxy.rollBackApplication(at: target, toBundleAt: staged, grant: grant, reply: done)
        }
        if let reply { throw HelperPolicy.refusal(fromReply: reply) { .privilegedReplaceFailed($0) } }
    }

    public func installCatalogueApp(_ bundleID: String, fromPackageAt package: String, list: SignedInstallCatalogue, grant: Data) async throws {
        let reply = try await call(timeout: packageTimeout) { proxy, done in
            proxy.installCatalogueApp(bundleID, fromPackageAt: package, list: list.data, signature: list.signatureText, grant: grant, reply: done)
        }
        if let reply { throw HelperPolicy.refusal(fromReply: reply) { .installerFailed($0) } }
    }

    public func replaceAppStoreApplication(at target: String, withStagedBundleAt staged: String) async throws {
        let reply = try await call(timeout: 30 * 60) { proxy, done in
            proxy.replaceAppStoreApplication(at: target, withStagedBundleAt: staged, reply: done)
        }
        if let reply { throw HelperPolicy.refusal(fromReply: reply) { .privilegedReplaceFailed($0) } }
    }

    public func restoreAppStoreApplication(at target: String, toBundleAt staged: String) async throws {
        let reply = try await call(timeout: 30 * 60) { proxy, done in
            proxy.restoreAppStoreApplication(at: target, toBundleAt: staged, reply: done)
        }
        if let reply { throw HelperPolicy.refusal(fromReply: reply) { .privilegedReplaceFailed($0) } }
    }

    public func releaseApplication(at target: String, bundleID: String, grant: Data) async throws {
        let reply = try await call(timeout: 10 * 60) { proxy, done in
            proxy.releaseApplication(at: target, bundleID: bundleID, grant: grant, reply: done)
        }
        if let reply { throw HelperPolicy.uninstallRefusal(fromReply: reply) }
    }

    /// One connection per request: checks the helper's signature, its protocol version, then sends the request.
    private func call(timeout: TimeInterval,
                      _ send: @escaping @Sendable (PatchedHelperProtocol, @escaping @Sendable (String?) -> Void) -> Void) async throws -> String? {
        do { try RealStateTripwire.check("the admin helper") }
        catch { throw InstallRefusal.adminReplaceUnavailable("\(error)") }
        guard let team = PrivilegedHelperIdentity.ownTeamID() else {
            throw InstallRefusal.adminReplaceUnavailable("this copy of Patched is not signed with a Developer ID")
        }
        let connection = NSXPCConnection(machServiceName: PrivilegedHelperIdentity.label, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: PatchedHelperProtocol.self)
        connection.setCodeSigningRequirement(try PrivilegedHelperIdentity.helperRequirement(team: team))
        connection.resume()
        defer { connection.invalidate() }
        let once = HelperReplyOnce()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            once.install(continuation)
            let unavailable: @Sendable (String) -> Void = { once.fail(InstallRefusal.adminReplaceUnavailable($0)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.fail(InstallRefusal.privilegedReplaceFailed("the admin helper did not answer within \(Int(timeout / 60)) minutes"))
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                unavailable("cannot reach the admin helper: \((error as NSError).domain) \((error as NSError).code)")
            }
            guard let helper = proxy as? PatchedHelperProtocol else { unavailable("the admin helper has the wrong interface"); return }
            helper.hello { version, _ in
                guard version == PrivilegedHelperIdentity.protocolVersion else {
                    unavailable("the admin helper speaks version \(version), this Patched \(PrivilegedHelperIdentity.protocolVersion)")
                    return
                }
                send(helper) { once.succeed($0) }
            }
        }
    }
}

/// Resumes a continuation exactly once: the reply, the connection's error handler and the timeout race.
final class HelperReplyOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Error>?
    private var early: Result<String?, Error>?
    func install(_ c: CheckedContinuation<String?, Error>) {
        let now = lock.withLock { () -> Result<String?, Error>? in
            if let early { return early }
            continuation = c; return nil
        }
        if let now { c.resume(with: now) }
    }
    func succeed(_ value: String?) { finish(.success(value)) }
    func fail(_ error: Error) { finish(.failure(error)) }
    private func finish(_ result: Result<String?, Error>) {
        let c = lock.withLock { () -> CheckedContinuation<String?, Error>? in
            if early != nil { return nil }
            early = result
            let c = continuation; continuation = nil; return c
        }
        c?.resume(with: result)
    }
}

// MARK: The installer's seams, served by the helper

/// `PrivilegedReplacing` through the helper: no prompt; the helper does its own checks of its own copy.
public struct HelperPrivilegedReplacer: PrivilegedReplacing {
    let helper: any PrivilegedHelperServing
    public init(helper: any PrivilegedHelperServing) { self.helper = helper }
    public func authorize() async throws -> any PrivilegedReplacementSession {
        guard helper.isActive else { throw InstallRefusal.adminReplaceUnavailable("the admin helper is not turned on") }
        return HelperReplacementSession(helper: helper)
    }
}

struct HelperReplacementSession: PrivilegedReplacementSession {
    let helper: any PrivilegedHelperServing
    /// The helper copies `replacement`; the transaction expects it moved, so the caller's copy is removed afterwards
    /// (it is in Patched's own staging folder).
    func replaceItem(at target: String, withItemAt replacement: String) async throws {
        try await helper.replaceApplication(at: target, withStagedBundleAt: replacement)
        let parent = (replacement as NSString).deletingLastPathComponent
        try? FileSafety.removeTree(replacement, within: parent)
    }
}

// MARK: Copying one file safely

public enum SafeFileCopy {
    /// Copies one regular file: the source is opened without following a link (a FIFO or device cannot hold the
    /// open), checked with fstat on the open descriptor, and read from that descriptor only; the destination is
    /// created new (never replacing anything), 0600, and synced. `expectOwner` refuses a source owned by anyone else.
    public static func copyRegularFile(_ source: String, to destination: String, maxBytes: Int64, expectOwner: uid_t? = nil) throws {
        let input = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw InstallRefusal.packageMalformed("cannot open \(source) (\(String(cString: strerror(errno))))") }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, FileSafety.isRegular(info) else { throw InstallRefusal.packageMalformed("\(source) is not a regular file") }
        if let expectOwner, info.st_uid != expectOwner { throw InstallRefusal.unsafePath("\(source) belongs to uid \(info.st_uid)") }
        guard info.st_size > 0, Int64(info.st_size) <= maxBytes else { throw InstallRefusal.tooLarge("\(source) is \(info.st_size) bytes") }
        let output = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw InstallRefusal.io("cannot create \(destination) (\(String(cString: strerror(errno))))") }
        var ok = false
        defer { close(output); if !ok { unlink(destination) } }
        _ = fcntl(input, F_SETFL, fcntl(input, F_GETFL) & ~O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var total: Int64 = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
            if count < 0 { if errno == EINTR { continue }; throw InstallRefusal.io("cannot read \(source)") }
            if count == 0 { break }
            total += Int64(count)
            guard total <= maxBytes else { throw InstallRefusal.tooLarge("\(source) grew past \(maxBytes) bytes") }
            var written = 0
            while written < count {
                let n = buffer.withUnsafeBytes { write(output, $0.baseAddress! + written, count - written) }
                if n < 0 { if errno == EINTR { continue }; throw InstallRefusal.io("cannot write \(destination)") }
                written += n
            }
        }
        guard total == Int64(info.st_size) else { throw InstallRefusal.io("\(source) changed while it was copied") }
        guard fsync(output) == 0 else { throw InstallRefusal.io("cannot sync \(destination)") }
        ok = true
    }
}
