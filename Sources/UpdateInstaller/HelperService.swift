import Foundation
import Darwin
import Security
import UpdateSources

// The privileged helper's side (runs as root, in the PatchedHelper launch daemon). See PrivilegedHelper.swift for
// the rules. Every check here is the helper's own, on its own copy; nothing the client says is believed.

/// Where the helper keeps its copies: root-owned, 0700, on the same volume as /Applications.
public enum HelperLocations {
    public static let root = "/Library/Application Support/Patched/Helper"

    /// Creates (or checks) the folder chain with root ownership and no write access for anyone else.
    static func prepare() throws -> String {
        let parent = (root as NSString).deletingLastPathComponent
        for (path, mode) in [(parent, mode_t(0o755)), (root, mode_t(0o700))] {
            if mkdir(path, mode) != 0 && errno != EEXIST { throw InstallRefusal.io("cannot create \(path)") }
            guard let info = FileSafety.lstatInfo(path), FileSafety.isDirectory(info), info.st_uid == 0 else {
                throw InstallRefusal.unsafePath("\(path) is not a root-owned folder")
            }
            if info.st_mode & 0o022 != 0 || info.st_mode & 0o7777 != mode { _ = chmod(path, mode) }
        }
        return root
    }

    /// A fresh folder for one request.
    static func freshWorkFolder() throws -> String {
        let base = try prepare()
        let path = base + "/" + UUID().uuidString
        guard mkdir(path, 0o700) == 0 else { throw InstallRefusal.io("cannot create \(path)") }
        return path
    }

    static func remove(_ path: String) {
        guard path.hasPrefix(root + "/") else { return }
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// What the helper read from the installed app: the pins for the update.
struct HelperInstalledApp {
    let path: String
    let facts: BundleFacts
    let team: String
    let owner: uid_t
    let group: gid_t
    let identity: FileSafety.Identity

    static func read(_ path: String, verifier: any CodeVerifying) throws -> HelperInstalledApp {
        try HelperPolicy.checkTarget(path)
        try FileSafety.requireNoSymlinks(path)
        guard let info = FileSafety.lstatInfo(path), FileSafety.isDirectory(info), let identity = FileSafety.directoryIdentity(path) else {
            throw InstallRefusal.bundleNotFound("\(path) is not an app folder")
        }
        if FileManager.default.fileExists(atPath: path + "/Contents/_MASReceipt") {
            throw InstallRefusal.appStoreManaged("\(path) is from the Mac App Store")
        }
        try FileSafety.requireNoImmutableFlags(path)
        let facts = try BundleFacts.read(bundleAt: path)
        guard let team = CodeSigningIdentity.teamID(ofBundleAt: URL(fileURLWithPath: path)), TeamIdentifier.isValid(team) else {
            throw InstallRefusal.cannotPinIdentity("\(path) has no Developer ID Team ID")
        }
        // The installed app must be what it says it is, or its Team ID pins nothing.
        try verifier.verifySignature(ofBundleAt: path, teamID: team)
        return HelperInstalledApp(path: path, facts: facts, team: team, owner: info.st_uid, group: info.st_gid, identity: identity)
    }
}

/// The work behind each request. One request at a time.
public final class HelperService: @unchecked Sendable {
    let verifier: any CodeVerifying
    let packages: any PackageVerifying
    let distributions: any PackageDistributionReading
    let run: SystemPackageVerifier.Runner
    /// The apps that may move from the App Store to their developer's own version (AppStoreSwap.swift).
    let appStoreSwaps: [AppStoreSwap]
    let appStoreMoves = AppStoreMoveMemory()
    private let lock = NSLock()
    private var busy = false
    /// What the helper took out of each app folder recently: the caller may ask for exactly that back (its restore
    /// after the new app failed a check), within `HelperPolicy.restoreWindow`.
    private var replaced: [String: (cdhash: Data, at: Date)] = [:]

    public init(verifier: any CodeVerifying = SystemCodeVerifier(), packages: any PackageVerifying = SystemPackageVerifier(),
                distributions: any PackageDistributionReading = SystemPackageDistributionReader(),
                run: @escaping SystemPackageVerifier.Runner = { ProcessRunner.run($0, $1, timeout: $2) },
                appStoreSwaps: [AppStoreSwap] = AppStoreSwaps.all) {
        self.verifier = verifier; self.packages = packages; self.distributions = distributions; self.run = run
        self.appStoreSwaps = appStoreSwaps
    }

    func exclusive<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard !busy else { throw InstallRefusal.busy("the admin helper is already working on another update") }
            busy = true
        }
        defer { lock.withLock { busy = false } }
        return try body()
    }

    // MARK: Replacing an app

    /// `caller` is the connecting process's effective uid: the staged bundle must belong to it.
    public func replaceApplication(at target: String, withStagedBundleAt staged: String, caller: uid_t) throws {
        try exclusive {
            try HelperPolicy.checkSource(staged, suffix: ".app")
            try FileSafety.requireNoSymlinks(staged)
            guard let stagedInfo = FileSafety.lstatInfo(staged), FileSafety.isDirectory(stagedInfo), stagedInfo.st_uid == caller else {
                throw InstallRefusal.unsafePath("\(staged) is not an app folder belonging to the caller")
            }
            let installed = try HelperInstalledApp.read(target, verifier: verifier)
            let work = try HelperLocations.freshWorkFolder()
            defer { HelperLocations.remove(work) }
            let copy = try ownCopy(of: staged, for: target, in: work, owner: installed.owner, group: installed.group,
                                   device: installed.identity.device)

            // The helper's own checks, on its own copy.
            try FileSafety.requireContainedSymlinks(copy)
            let new = try BundleFacts.read(bundleAt: copy)
            guard new.bundleID == installed.facts.bundleID else {
                throw InstallRefusal.signatureInvalid("the update is \(new.bundleID), the installed app is \(installed.facts.bundleID)")
            }
            try verifier.verifySignature(ofBundleAt: copy, teamID: installed.team)
            try verifier.assessGatekeeper(ofBundleAt: copy)
            let newHash = Self.cdhash(copy)
            let upgrade = HelperPolicy.isUpgrade(newShort: new.shortVersion, newBuild: new.build,
                                                 oldShort: installed.facts.shortVersion, oldBuild: installed.facts.build)
            if !upgrade && !isRestore(target: target, cdhash: newHash) {
                throw InstallRefusal.notNewer("\(InstallTarget.versionText(new.shortVersion, new.build)) is not newer than the installed \(InstallTarget.versionText(installed.facts.shortVersion, installed.facts.build))")
            }
            let oldHash = Self.cdhash(target)

            try swapIntoPlace(target, from: work, replacing: installed.identity) {
                try verifier.verifySignature(ofBundleAt: target, teamID: installed.team)
            }
            if let oldHash { lock.withLock { replaced[target] = (oldHash, Date()) } }
        }
    }

    /// The helper's own copy of `staged`, in a folder only root can write, with the installed app's owner and group.
    func ownCopy(of staged: String, for target: String, in work: String, owner: uid_t, group: gid_t, device: UInt64) throws -> String {
        let copy = work + "/" + (target as NSString).lastPathComponent
        // ditto keeps the bundle's symlinks, extended attributes and signature; fixed arguments, no shell.
        let copied = run("/usr/bin/ditto", ["--noqtn", staged, copy], 15 * 60)
        guard copied.succeeded else { throw InstallRefusal.io("ditto: \(copied.summary)") }
        try Self.takeOwnership(of: copy, owner: owner, group: group)
        guard FileSafety.directoryIdentity(copy)?.device == device else {
            throw InstallRefusal.unsafePath("the helper's folder is not on the same volume as \(target)")
        }
        return copy
    }

    /// Last look, then one atomic swap. Both folders are held open and the swap is made relative to them, so a
    /// folder in the path that is moved or replaced by a link (a subfolder of /Applications that someone else
    /// can write, or /Applications itself for an admin) cannot redirect it. The old app is then in `work`. When
    /// `check` refuses what is now at the target, the old app is put straight back.
    func swapIntoPlace(_ target: String, from work: String, replacing identity: FileSafety.Identity, check: () throws -> Void) throws {
        let parent = try Self.openApplicationsFolder(containing: target)
        defer { close(parent) }
        let workFolder = open(work, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard workFolder >= 0 else { throw InstallRefusal.io("cannot open \(work)") }
        defer { close(workFolder) }
        let name = (target as NSString).lastPathComponent
        var now = stat()
        guard fstatat(parent, name, &now, AT_SYMLINK_NOFOLLOW) == 0, FileSafety.isDirectory(now),
              FileSafety.Identity(device: UInt64(now.st_dev), inode: UInt64(now.st_ino)) == identity else {
            throw InstallRefusal.io("\(target) changed while the update was being checked")
        }
        guard renameatx_np(workFolder, name, parent, name, UInt32(RENAME_SWAP)) == 0 else {
            throw InstallRefusal.swapFailed("renameatx_np: \(String(cString: strerror(errno)))")
        }
        do { try check() } catch {
            _ = renameatx_np(workFolder, name, parent, name, UInt32(RENAME_SWAP))
            throw error
        }
    }

    /// The folder that holds `target` (already checked by `HelperPolicy.checkTarget`), opened one component at a time
    /// from /Applications without following a link.
    static func openApplicationsFolder(containing target: String) throws -> Int32 {
        let parts = target.split(separator: "/").map(String.init)
        guard parts.count == 2 || parts.count == 3, parts[0] == "Applications" else { throw InstallRefusal.unsafePath(target) }
        var folder = open("/Applications", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw InstallRefusal.unsafePath("cannot open /Applications") }
        if parts.count == 3 {
            let inner = openat(folder, parts[1], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(folder)
            guard inner >= 0 else { throw InstallRefusal.unsafePath("cannot open /Applications/\(parts[1]) without following a link") }
            folder = inner
        }
        return folder
    }

    /// Gives every item in the copy the installed app's owner and group, without following a symlink, and takes off
    /// group and other write access and set-user-ID and set-group-ID bits: the signature does not cover file modes,
    /// so a genuine app with such a bit added must not become a root-owned set-user-ID program.
    static func takeOwnership(of root: String, owner: uid_t, group: gid_t) throws {
        var paths = [root]
        guard let walker = FileManager.default.enumerator(atPath: root) else { throw InstallRefusal.io("cannot read \(root)") }
        while let relative = walker.nextObject() as? String { paths.append(root + "/" + relative) }
        for path in paths {
            guard let info = FileSafety.lstatInfo(path) else { throw InstallRefusal.io("cannot read \(path)") }
            guard lchown(path, owner, group) == 0 else { throw InstallRefusal.io("cannot set the owner of \(path)") }
            if FileSafety.isSymlink(info) { continue }
            let mode = info.st_mode & 0o7777 & ~mode_t(S_ISUID | S_ISGID | S_IWGRP | S_IWOTH)
            guard chmod(path, mode) == 0 else { throw InstallRefusal.io("cannot set the mode of \(path)") }
        }
    }

    private func isRestore(target: String, cdhash: Data?) -> Bool {
        guard let cdhash else { return false }
        return lock.withLock {
            guard let record = replaced[target] else { return false }
            return record.cdhash == cdhash && Date().timeIntervalSince(record.at) < HelperPolicy.restoreWindow
        }
    }

    /// The code directory hash of a bundle's signature.
    static func cdhash(_ path: String) -> Data? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoUnique as String] as? Data
    }

    // MARK: Installing a package

    public func installPackage(at package: String, forApplicationAt target: String, caller: uid_t) throws {
        try exclusive {
            try HelperPolicy.checkSource(package, suffix: ".pkg")
            try FileSafety.requireNoSymlinks(package)
            let installed = try HelperInstalledApp.read(target, verifier: verifier)
            let work = try HelperLocations.freshWorkFolder()
            defer { HelperLocations.remove(work) }
            let copy = work + "/update.pkg"
            try SafeFileCopy.copyRegularFile(package, to: copy, maxBytes: HelperPolicy.maxPackageBytes, expectOwner: caller)
            // Developer ID Installer from the installed app's team, notarised, flat.
            try packages.verifyPackage(at: copy, teamID: installed.team)
            // The package must say which version of the app it installs (its Distribution, or the PackageInfo of one of
            // its components), and none of those may be older than the installed app: no downgrades.
            let scratch = work + "/distribution"
            guard mkdir(scratch, 0o700) == 0 else { throw InstallRefusal.io("cannot create \(scratch)") }
            let bundleID = installed.facts.bundleID
            var distribution = PackageDistribution.Versions()
            do {
                let data = try distributions.distribution(ofPackageAt: copy, scratch: scratch)
                distribution = try PackageDistribution.versions(in: data, bundleID: bundleID)
            } catch let refusal as InstallRefusal where FileSafety.exists(scratch + "/expanded") {
                // A component package has no Distribution; its PackageInfo is read below.
                _ = refusal
            }
            let found = HelperPolicy.versionsToCheck(
                distribution: distribution,
                components: PackageDistribution.componentVersions(expandedAt: scratch + "/expanded", bundleID: bundleID))
            guard !found.isEmpty else {
                throw InstallRefusal.packageVersionMismatch("the package does not say which version of \(bundleID) it installs")
            }
            for version in found where HelperPolicy.isDowngrade(packageVersion: version, installedShort: installed.facts.shortVersion) {
                throw InstallRefusal.packageVersionMismatch("the package holds \(bundleID) \(version), older than the installed \(installed.facts.shortVersion ?? "?")")
            }
            // Apple's own command-line installer, fixed arguments, to the boot volume only.
            let result = run("/usr/sbin/installer", ["-pkg", copy, "-target", "/"], 40 * 60)
            guard result.succeeded else { throw InstallRefusal.installerFailed("installer: \(result.summary)") }
        }
    }
}
