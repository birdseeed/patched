import Foundation
import CryptoKit
import Darwin
import Security
import UpdateSources

// Rolling back an app that the privileged helper updated (THREAT-MODEL.md, "Rolling back through the helper").
//
// A rollback is a downgrade, so the helper's usual "strictly newer" rule cannot protect it. Three things do instead:
// - An administrator approves each one: Patched shows macOS's own password prompt, and the helper checks that grant
//   itself with macOS before it looks at anything else.
// - The helper only puts back the exact files it took out. When it replaces an app it writes down, in a folder only
//   root can read or write, a digest of the whole old bundle and which build it put in its place. What the caller
//   offers must match that digest, and that newer build must still be the one installed.
// - Every check an update gets (Team ID, bundle ID, signature, Gatekeeper, atomic swap, check afterwards) still applies.

// MARK: A digest of a whole app

/// SHA-256 over everything in a bundle: each item's path, kind, whether it can be run, and its contents or link
/// destination. A code signature alone would not do: nested code is checked against its developer, not its version, so a
/// bundle can hold a different (older) build of a nested tool and still verify. Owners, dates and other mode bits are
/// left out, because a backup copy does not keep them.
public enum BundleDigest {
    static let maxEntries = 1_000_000

    /// Lower-case hex. Throws on anything that is not a file, folder or link, and on anything it cannot read.
    public static func sha256Hex(ofTreeAt root: String) throws -> String {
        guard let info = FileSafety.lstatInfo(root), FileSafety.isDirectory(info) else {
            throw InstallRefusal.unsafePath("\(root) is not a folder")
        }
        var hash = SHA256(), entries = 0
        hash.update(data: Data("patched-bundle-digest-v1".utf8))
        try add(folder: root, relative: "", to: &hash, entries: &entries)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func add(folder: String, relative: String, to hash: inout SHA256, entries: inout Int) throws {
        // Throws when the folder cannot be read: an enumerator would skip it silently.
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder) }
        catch { throw InstallRefusal.io("cannot read \(folder)") }
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            entries += 1
            guard entries <= maxEntries else { throw InstallRefusal.tooLarge("\(folder) holds too many files") }
            let path = folder + "/" + name, inside = relative + "/" + name
            guard let info = FileSafety.lstatInfo(path) else { throw InstallRefusal.io("cannot read \(path)") }
            if FileSafety.isDirectory(info) {
                field("d", &hash); field(inside, &hash)
                try add(folder: path, relative: inside, to: &hash, entries: &entries)
            } else if FileSafety.isSymlink(info) {
                guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else {
                    throw InstallRefusal.io("cannot read the link \(path)")
                }
                field("l", &hash); field(inside, &hash); field(destination, &hash)
            } else if FileSafety.isRegular(info) {
                field(info.st_mode & 0o100 != 0 ? "x" : "f", &hash); field(inside, &hash)
                hash.update(data: try contents(path))
            } else {
                throw InstallRefusal.unsafePath("\(path) is not a file, folder or link")
            }
        }
    }

    /// Length first, so no two different trees can produce the same bytes.
    private static func field(_ text: String, _ hash: inout SHA256) {
        let bytes = Data(text.utf8)
        withUnsafeBytes(of: UInt64(bytes.count).bigEndian) { hash.update(bufferPointer: $0) }
        hash.update(data: bytes)
    }

    /// The SHA-256 of one regular file, opened without following a link.
    private static func contents(_ path: String) throws -> Data {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw InstallRefusal.io("cannot open \(path)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, FileSafety.isRegular(info) else { throw InstallRefusal.unsafePath("\(path) is not a regular file") }
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 { if errno == EINTR { continue }; throw InstallRefusal.io("cannot read \(path)") }
            if count == 0 { break }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
        }
        return Data(hash.finalize())
    }
}

// MARK: What the helper remembers

/// What the helper took out of one app's place, and what it put there.
public struct HelperRollbackRecord: Codable, Sendable, Equatable {
    public let target: String
    public let bundleID: String
    public let teamID: String
    public let previousShortVersion: String?
    public let previousBuild: String?
    /// `BundleDigest` of the bundle that was taken out.
    public let previousDigest: String
    /// Code directory hash (hex) of the bundle that was put in place.
    public let installedCDHash: String

    public init(target: String, bundleID: String, teamID: String, previousShortVersion: String?, previousBuild: String?,
                previousDigest: String, installedCDHash: String) {
        self.target = target; self.bundleID = bundleID; self.teamID = teamID
        self.previousShortVersion = previousShortVersion; self.previousBuild = previousBuild
        self.previousDigest = previousDigest; self.installedCDHash = installedCDHash
    }
}

/// One record per app, in the helper's own root-only folder. Only the last replacement is kept, so at most one step back
/// is ever possible, and it is used up by going back.
public struct HelperRollbackLedger: Sendable {
    public let directory: String
    let owner: uid_t
    /// `owner` is root in the helper; checks use their own account.
    public init(directory: String, owner: uid_t = 0) { self.directory = directory; self.owner = owner }

    func path(for target: String) -> String {
        directory + "/" + SHA256.hash(data: Data(target.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    /// The folder must be a real one that only its owner can change. Creates it when missing.
    private func requireFolder() throws {
        if mkdir(directory, 0o700) != 0 && errno != EEXIST { throw InstallRefusal.io("cannot create \(directory)") }
        guard let info = FileSafety.lstatInfo(directory), FileSafety.isDirectory(info), info.st_uid == owner, info.st_mode & 0o077 == 0 else {
            throw InstallRefusal.unsafePath("\(directory) is not a private folder of uid \(owner)")
        }
    }

    public func write(_ record: HelperRollbackRecord) throws {
        try requireFolder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileSafety.writeAtomically(try encoder.encode(record), to: path(for: record.target))
    }

    public func remove(_ target: String) { unlink(path(for: target)) }

    /// nil when there is no record, or none that can be trusted.
    public func read(_ target: String) -> HelperRollbackRecord? {
        let file = path(for: target)
        guard (try? requireFolder()) != nil, let info = FileSafety.lstatInfo(file), FileSafety.isRegular(info),
              info.st_uid == owner, info.st_mode & 0o022 == 0, let data = FileSafety.readSmallFile(file, limit: 64 * 1024),
              let record = try? JSONDecoder().decode(HelperRollbackRecord.self, from: data), record.target == target else { return nil }
        return record
    }
}

extension HelperPolicy {
    /// Before anything is copied: is there something to undo, and is it still the thing that is installed?
    public static func checkRollBack(_ record: HelperRollbackRecord?, bundleID: String, teamID: String,
                                     installedCDHash: String?) throws -> HelperRollbackRecord {
        guard let record else { throw InstallRefusal.rollbackNotRecorded("the admin helper has no record of replacing this app") }
        guard record.bundleID == bundleID, record.teamID == teamID else {
            throw InstallRefusal.rollbackNotRecorded("the installed app is no longer the one the admin helper updated")
        }
        guard let installedCDHash, installedCDHash == record.installedCDHash else {
            throw InstallRefusal.rollbackNotRecorded("the installed version is not the one the admin helper put in place")
        }
        return record
    }

    /// The helper's own copy of what it was offered must be exactly what it took out.
    public static func checkRestored(digest: String, against record: HelperRollbackRecord) throws {
        guard digest == record.previousDigest else {
            throw InstallRefusal.signatureInvalid("the backup is not exactly the version the admin helper replaced")
        }
    }
}

// MARK: The administrator's approval

/// macOS's own right for changes by an administrator. It is built in, so unlike a right of our own nobody can define it
/// first with weaker rules (any process may add a right that does not exist yet).
enum HelperRollbackRight {
    static let name = kAuthorizationRightExecute

    static func copy(_ authorization: AuthorizationRef, flags: AuthorizationFlags, prompt: String? = nil) -> OSStatus {
        name.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { item in
                var rights = AuthorizationRights(count: 1, items: item)
                guard let prompt else { return AuthorizationCopyRights(authorization, &rights, nil, flags, nil) }
                var text = Array(prompt.utf8)
                return text.withUnsafeMutableBytes { bytes in
                    kAuthorizationEnvironmentPrompt.withCString { key in
                        var entry = AuthorizationItem(name: key, valueLength: bytes.count, value: bytes.baseAddress, flags: 0)
                        return withUnsafeMutablePointer(to: &entry) { entry in
                            var environment = AuthorizationEnvironment(count: 1, items: entry)
                            return AuthorizationCopyRights(authorization, &rights, &environment, flags, nil)
                        }
                    }
                }
            }
        }
    }
}

/// The helper's side: did an administrator really approve this? Behind a seam for checks.
public protocol RollbackGrantChecking: Sendable {
    /// Throws `adminDenied` unless macOS confirms the grant.
    func check(_ grant: Data) throws
}

public struct SystemRollbackGrantCheck: RollbackGrantChecking {
    public init() {}
    public func check(_ grant: Data) throws {
        guard grant.count == MemoryLayout<AuthorizationExternalForm>.size else { throw InstallRefusal.adminDenied("not an authorization") }
        var form = AuthorizationExternalForm()
        withUnsafeMutableBytes(of: &form) { _ = grant.copyBytes(to: $0) }
        var reference: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&form, &reference) == errAuthorizationSuccess, let reference else {
            throw InstallRefusal.adminDenied("macOS does not know this authorization")
        }
        defer { AuthorizationFree(reference, []) }
        // No interaction: the helper never prompts. It only asks macOS whether the caller's grant holds.
        let status = HelperRollbackRight.copy(reference, flags: [.extendRights])
        guard status == errAuthorizationSuccess else { throw InstallRefusal.adminDenied("no administrator approved this (\(status))") }
    }
}

/// An approval to pass to the helper. `end` gives it up.
public struct RollbackGrant: Sendable {
    public let data: Data
    let onEnd: @Sendable () -> Void
    public init(data: Data, onEnd: @escaping @Sendable () -> Void = {}) { self.data = data; self.onEnd = onEnd }
    public func end() { onEnd() }
}

/// Patched's side: asks the person at the Mac.
public protocol RollbackAuthorizing: Sendable {
    /// Shows macOS's administrator prompt. Throws `adminDenied` when it is cancelled.
    func authorize(prompt: String) async throws -> RollbackGrant
}

public struct SystemRollbackAuthorizer: RollbackAuthorizing {
    public init() {}

    public func authorize(prompt: String) async throws -> RollbackGrant {
        do { try RealStateTripwire.check("macOS's administrator prompt") }
        catch { throw InstallRefusal.adminDenied("\(error)") }
        // The prompt blocks its thread until it is answered.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try Self.ask(prompt) }) }
        }
    }

    private final class Box: @unchecked Sendable {
        let reference: AuthorizationRef
        init(_ reference: AuthorizationRef) { self.reference = reference }
    }

    private static func ask(_ prompt: String) throws -> RollbackGrant {
        var created: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &created) == errAuthorizationSuccess, let reference = created else {
            throw InstallRefusal.adminDenied("macOS could not start an authorization")
        }
        let status = HelperRollbackRight.copy(reference, flags: [.interactionAllowed, .extendRights, .preAuthorize], prompt: prompt)
        var form = AuthorizationExternalForm()
        guard status == errAuthorizationSuccess, AuthorizationMakeExternalForm(reference, &form) == errAuthorizationSuccess else {
            AuthorizationFree(reference, [.destroyRights])
            if status == errAuthorizationInteractionNotAllowed { throw InstallRefusal.needsInteractiveAdmin("macOS cannot show its password prompt here") }
            throw InstallRefusal.adminDenied(status == errAuthorizationCanceled ? "the password prompt was cancelled" : "authorization failed (\(status))")
        }
        let box = Box(reference)
        return RollbackGrant(data: withUnsafeBytes(of: &form) { Data($0) }) { AuthorizationFree(box.reference, [.destroyRights]) }
    }
}

// MARK: The installer's seam

/// `PrivilegedReplacing` for a rollback through the helper: one administrator prompt, then the helper's own checks.
struct HelperRollbackReplacer: PrivilegedReplacing {
    let helper: any PrivilegedHelperServing
    let authorizer: any RollbackAuthorizing
    let prompt: String

    func authorize() async throws -> any PrivilegedReplacementSession {
        guard helper.isActive else { throw InstallRefusal.adminReplaceUnavailable("the admin helper is not turned on") }
        return HelperRollbackSession(helper: helper, grant: try await authorizer.authorize(prompt: prompt))
    }
}

final class HelperRollbackSession: PrivilegedReplacementSession, @unchecked Sendable {
    private let helper: any PrivilegedHelperServing
    private let lock = NSLock()
    private var grant: RollbackGrant?
    init(helper: any PrivilegedHelperServing, grant: RollbackGrant) { self.helper = helper; self.grant = grant }
    deinit { grant?.end() }

    /// The first replacement is the rollback. A second one puts the newer version back after a failed check: an
    /// ordinary upgrade, which needs no approval.
    func replaceItem(at target: String, withItemAt replacement: String) async throws {
        let approved = lock.withLock { () -> RollbackGrant? in defer { grant = nil }; return grant }
        guard let approved else {
            return try await HelperReplacementSession(helper: helper).replaceItem(at: target, withItemAt: replacement)
        }
        defer { approved.end() }
        try await helper.rollBackApplication(at: target, toBundleAt: replacement, grant: approved.data)
        try? FileSafety.removeTree(replacement, within: (replacement as NSString).deletingLastPathComponent)
    }
}
