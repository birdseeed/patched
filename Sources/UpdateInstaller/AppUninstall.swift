import Foundation
import Darwin
import UpdateSources

// Uninstalling one app, for a person's own choice of that app (THREAT-MODEL.md, "Uninstalling an app").
//
// Patched moves the app itself to the Bin and nothing else, so it can be put back until the Bin is emptied. Settings,
// documents and anything the app installed elsewhere stay.
//
// For an app that belongs to the system, or to another account, the admin helper first checks an administrator's approval
// with macOS, then puts the person's own complete copy of the app in its place. The move to the Bin is then the person's own.

public struct AppUninstallReport: Sendable, Equatable {
    /// Set when Homebrew still lists the app: the command that puts its list right.
    public let homebrewCommand: String?
    public init(homebrewCommand: String? = nil) { self.homebrewCommand = homebrewCommand }
}

extension UpdateInstaller {
    /// Moves one item to the person's Bin. Refused under the test tripwire.
    public static let moveToBin: @Sendable (String) throws -> Void = { path in
        try RealStateTripwire.check("the Bin")
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
    }

    /// What must be true of an app before Patched will uninstall it. An unsigned or damaged app is allowed: being able to
    /// remove one matters, and nothing here trusts its signature. Read-only.
    func inspectForUninstall(_ appPath: String) throws -> InstallTarget {
        guard appPath.lowercased().hasSuffix(".app") else { throw InstallRefusal.unsafePath("\(appPath) is not an .app bundle") }
        try FileSafety.requireNoSymlinks(appPath)
        guard let info = FileSafety.lstatInfo(appPath), FileSafety.isDirectory(info), let identity = FileSafety.directoryIdentity(appPath) else {
            throw InstallRefusal.unsafePath("\(appPath) is not a directory")
        }
        // macOS's own apps carry the restricted flag.
        guard info.st_flags & UInt32(SF_RESTRICTED | SF_IMMUTABLE | UF_IMMUTABLE) == 0 else {
            throw InstallRefusal.unsafePath("\(appPath) is protected by macOS")
        }
        let facts = try BundleFacts.readToUninstall(bundleAt: appPath)
        guard facts.bundleID.caseInsensitiveCompare(Uninstall.bundleID) != .orderedSame else {
            throw InstallRefusal.unsafePath("Patched has its own way to uninstall itself")
        }
        return InstallTarget(path: appPath, facts: facts, teamID: teamIDReader(appPath) ?? "", identity: identity)
    }

    /// Uninstalls the app at `appPath`. It is quit only with `quitIfRunning`, which the caller must have asked about.
    public func uninstall(appAt appPath: String, quitIfRunning: Bool,
                          trash: @Sendable (String) throws -> Void = UpdateInstaller.moveToBin) async throws -> AppUninstallReport {
        var target = try inspectForUninstall(appPath)
        guard !appPolicies().names(target.facts.bundleID) else { throw InstallRefusal.heldByOrganisation(target.facts.bundleID) }
        let lock = try begin(target)
        defer { withExtendedLifetime(lock) {} }
        if !quitIfRunning, !runningApps.runningInstances(bundleID: target.facts.bundleID, path: target.path).isEmpty {
            throw InstallRefusal.appRunning(target.name)
        }
        guard access(target.parent, W_OK | X_OK) == 0 else {
            throw InstallRefusal.needsAdmin("\(target.parent) can't be changed by this account")
        }
        // The password comes first, so cancelling it leaves the app open.
        let approved = Self.likelyNeedsAdmin(appPath: target.path, uid: uid) ? try await approveRelease(of: target) : nil
        defer { approved?.grant.end() }
        let cask = homebrew?.inventory().record(forAppAt: target.path)

        if try await ensureNotRunning(target, quit: quitIfRunning, allowHelpers: true) {
            // It may have updated itself while it quit.
            let now = try inspectForUninstall(appPath)
            guard now.facts.bundleID == target.facts.bundleID else { throw InstallRefusal.io("\(appPath) is a different app now") }
            target = now
        }
        // The app's own background helpers are asked to quit too. One that stays only runs until the Mac restarts, as it
        // does when an app is dragged to the Bin.
        try? await ensureNoHelpers(name: target.name, path: target.path, grace: 0, quit: true)

        if let approved {
            try await approved.helper.releaseApplication(at: target.path, bundleID: target.facts.bundleID, grant: approved.grant.data)
            // The same app, but this account's own copy of it.
            let now = try inspectForUninstall(appPath)
            guard now.facts == target.facts else { throw InstallRefusal.io("\(appPath) is a different app now") }
            target = now
        }
        guard FileSafety.directoryIdentity(target.path) == target.identity else {
            throw InstallRefusal.io("\(target.path) changed while it was being uninstalled")
        }
        do { try trash(target.path) }
        catch let refusal as InstallRefusal { throw refusal }
        catch { throw InstallRefusal.io("could not move \(target.path) to the Bin: \(error.localizedDescription)") }
        guard FileSafety.directoryIdentity(target.path) != target.identity else {
            throw InstallRefusal.io("\(target.path) is still there")
        }
        guard let homebrew, let cask else { return AppUninstallReport() }
        return AppUninstallReport(homebrewCommand: await homebrew.forget(cask, appAt: target.path))
    }

    private func approveRelease(of target: InstallTarget) async throws -> (helper: any PrivilegedHelperServing, grant: RollbackGrant) {
        guard let adminPath, adminPath.helperActive, let helper = adminPath.helper else {
            throw InstallRefusal.adminReplaceUnavailable("the admin helper is not turned on")
        }
        if let problem = adminPath.session.interactiveProblem() { throw InstallRefusal.needsInteractiveAdmin(problem) }
        let name = (target.name as NSString).deletingPathExtension
        return (helper, try await adminPath.rollbackAuthorizer.authorize(prompt: String(localized: "Patched wants to uninstall \(name).")))
    }
}

extension HomebrewService {
    /// Has Homebrew drop its record of an app that is already in the Bin. Otherwise `brew upgrade` could install it again.
    /// Returns nil once the record is gone, else the command that would do it. Homebrew is only run when all it would do is
    /// tidy its own folder: never for a cask that holds another app or runs the developer's own steps.
    func forget(_ cask: HomebrewCaskRecord, appAt path: String) async -> String? {
        let arguments = ["uninstall", "--cask", "--force", cask.commandName]
        let command = (["brew"] + arguments).joined(separator: " ")
        guard isKeepingRecords, cask.appPaths == [path], FileSafety.pathState(path) == .absent,
              let kinds = cask.uninstallKinds, kinds.isSubset(of: Self.reinstallable),
              case .found(let installation) = installation(at: cask.prefix) else { return command }
        _ = await run(installation, arguments, timeout: Timeouts.query)
        return HomebrewInventory.record(token: cask.token, prefix: cask.prefix) == nil ? nil : command
    }
}

// MARK: The helper's side

extension HelperPolicy {
    /// Whether an account may already take things out of a folder. The helper only gives an app to someone who could then
    /// move it, so a standard user can't end up owning an app in /Applications that every account opens.
    public static func canTakeOut(ofFolderOwnedBy owner: uid_t, group: gid_t, mode: mode_t, caller: uid_t, groups: Set<gid_t>) -> Bool {
        if owner == caller { return mode & 0o200 != 0 }
        if groups.contains(group) { return mode & 0o020 != 0 }
        return mode & 0o002 != 0
    }

    /// Refuses a tree the helper must not copy for someone else: one with a file that also has a name outside it (whose
    /// contents the copy would give away), a device, pipe or socket, or anything on another volume.
    public static func requireSelfContained(_ root: String) throws {
        var links: [UInt64: (found: Int, expected: Int, path: String)] = [:]
        guard let base = FileSafety.lstatInfo(root) else { throw InstallRefusal.io("cannot read \(root)") }
        for relative in try paths(in: root) {
            let path = root + "/" + relative
            guard let info = FileSafety.lstatInfo(path) else { throw InstallRefusal.io("cannot read \(path)") }
            guard info.st_dev == base.st_dev else { throw InstallRefusal.unsafePath("\(path) is on another volume") }
            guard FileSafety.isDirectory(info) || FileSafety.isRegular(info) || FileSafety.isSymlink(info) else {
                throw InstallRefusal.unsafePath("\(path) is not a file, folder or link")
            }
            if !FileSafety.isDirectory(info), info.st_nlink > 1 {
                links[UInt64(info.st_ino), default: (0, Int(info.st_nlink), path)].found += 1
            }
        }
        if let outside = links.values.first(where: { $0.found < $0.expected }) {
            throw InstallRefusal.unsafePath("\(outside.path) is also linked from outside the app")
        }
    }

    /// Refuses a copy that isn't the whole app: the same bundle ID and version, the same signature if there is one (it need
    /// not be valid), and the same files, by name, kind and size, with links that lead to the same place.
    @_spi(Testing) public static func requireSameApp(_ copy: String, as original: String) throws {
        func differs(_ what: String) -> InstallRefusal { .io("the copy of \(original) is not complete: \(what)") }
        guard try BundleFacts.readToUninstall(bundleAt: copy) == BundleFacts.readToUninstall(bundleAt: original) else { throw differs("Info.plist") }
        guard HelperService.cdhash(copy) == HelperService.cdhash(original) else { throw differs("signature") }
        let wanted = try paths(in: original)
        guard try Set(paths(in: copy)) == Set(wanted) else { throw differs("files") }
        for relative in wanted {
            let old = original + "/" + relative, new = copy + "/" + relative
            guard let was = FileSafety.lstatInfo(old), let now = FileSafety.lstatInfo(new), was.st_mode & S_IFMT == now.st_mode & S_IFMT,
                  FileSafety.isDirectory(was) || was.st_size == now.st_size else { throw differs(relative) }
            if FileSafety.isSymlink(was) {
                let link = FileManager.default.destinationOfSymbolicLink(atPath:)
                guard try link(old) == link(new) else { throw differs(relative) }
            }
        }
    }

    /// Everything under `root`, relative to it. A folder that can't be read is an error, not an empty folder.
    private static func paths(in root: String) throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: root) }

    /// What the helper said about an uninstall. Its own failures (`io_error`, `swap_failed` and the rest) all become
    /// `privilegedReplaceFailed`: `io` is for what went wrong on this side, in the move to the Bin.
    @_spi(Testing) public static func uninstallRefusal(fromReply reply: String) -> InstallRefusal {
        let parts = reply.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let text = "the admin helper refused: " + (parts.count > 1 ? parts[1] : "")
        switch parts[0] {
        case "bundle_not_found": return .bundleNotFound(text)
        case "not_enough_space": return .notEnoughSpace(text)
        default: return refusal(fromReply: reply) { .privilegedReplaceFailed("\(parts[0]): \($0)") }
        }
    }

    static func groups(of user: uid_t) -> Set<gid_t> {
        guard let entry = getpwuid(user) else { return [] }
        var count: Int32 = 512
        var found = [Int32](repeating: 0, count: Int(count))
        _ = getgrouplist(entry.pointee.pw_name, Int32(bitPattern: entry.pointee.pw_gid), &found, &count)
        return Set(found.prefix(max(0, min(Int(count), found.count))).map { gid_t(bitPattern: $0) })
    }
}

extension HelperService {
    /// Puts `caller`'s own copy of the app at `target` in its place, so that their own Patched can move it to their Bin.
    /// `grant` is the external form of an authorization that an administrator approved; it is checked before anything else.
    public func releaseApplication(at target: String, bundleID: String, grant: Data, caller: uid_t) throws {
        try exclusive {
            try grants.check(grant)
            try HelperPolicy.checkTarget(target)
            try FileSafety.requireNoSymlinks(target)
            let parent = try Self.openApplicationsFolder(containing: target)
            defer { close(parent) }
            var folder = stat()
            guard caller != 0, fstat(parent, &folder) == 0,
                  HelperPolicy.canTakeOut(ofFolderOwnedBy: folder.st_uid, group: folder.st_gid, mode: folder.st_mode, caller: caller,
                                          groups: HelperPolicy.groups(of: caller)) else {
                throw InstallRefusal.adminDenied("this account can't take apps out of the folder")
            }
            let identity = try Self.checkRelease(of: target, bundleID: bundleID)
            let work = try HelperLocations.freshWorkFolder()
            // Holds the copy until the swap, and the original after it.
            defer { HelperLocations.remove(work) }
            try Self.handOver(target, identity, in: parent, work: work, to: caller)
            ledger.remove(target)
        }
    }

    /// Which folder was checked. Read before the checks, so that an app put in its place afterwards is never the one replaced.
    @_spi(Testing) public static func checkRelease(of target: String, bundleID: String) throws -> FileSafety.Identity {
        guard let identity = FileSafety.directoryIdentity(target) else { throw InstallRefusal.bundleNotFound("\(target) is not an app folder") }
        do { try FileSafety.requireNoImmutableFlags(target) }
        catch InstallRefusal.needsAdmin(let detail) { throw InstallRefusal.unsafePath(detail) }
        let found = try BundleFacts.readToUninstall(bundleAt: target).bundleID
        guard found == bundleID else { throw InstallRefusal.io("\(target) is not the app that was approved") }
        guard found.caseInsensitiveCompare(Uninstall.bundleID) != .orderedSame else {
            throw InstallRefusal.unsafePath("\(target) is Patched itself")
        }
        return identity
    }

    /// Copies the app into `work`, gives the copy to `caller`, and swaps the two. The original is never changed: macOS's App
    /// Management protection refuses that even to root, while a swap, which updates use too, is allowed. Until the swap
    /// the original is in place; after it a checked, complete copy is. `parent` is the open folder that holds `target`.
    @_spi(Testing) public static func handOver(_ target: String, _ identity: FileSafety.Identity, in parent: Int32, work: String, to caller: uid_t) throws {
        guard let info = FileSafety.lstatInfo(target), FileSafety.directoryIdentity(target) == identity else {
            throw InstallRefusal.io("\(target) changed while it was being checked")
        }
        try HelperPolicy.requireSelfContained(target)
        let copy = work + "/" + (target as NSString).lastPathComponent
        try copyApp(target, to: copy)
        try takeOwnership(of: copy, owner: caller, group: info.st_gid)
        // Moving a folder needs write access to the folder itself.
        guard chmod(copy, (info.st_mode & 0o755) | 0o700) == 0 else { throw InstallRefusal.io("cannot set the mode of \(copy)") }
        try HelperPolicy.requireSameApp(copy, as: target)
        // Again, in case a link was added while it was being copied.
        try HelperPolicy.requireSelfContained(target)
        try swap(target, in: parent, from: work, replacing: identity) {}
    }

    /// Clones the files where the volume can, which takes no time or space; otherwise there must be room for all of them.
    private static func copyApp(_ app: String, to copy: String) throws {
        let folder = (copy as NSString).deletingLastPathComponent
        let clones = (try? URL(fileURLWithPath: folder).resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning ?? false
        if !clones {
            let size = try FileManager.default.subpathsOfDirectory(atPath: app).reduce(Int64(0)) { $0 + FileSafety.lstatInfoSize(app + "/" + $1) }
            try requireSpace(free: FileSafety.freeBytes(folder), size: size)
        }
        do { try FileManager.default.copyItem(atPath: app, toPath: copy) }
        catch let error as CocoaError where error.code == .fileWriteOutOfSpace { throw InstallRefusal.notEnoughSpace("copying \(app)") }
        catch { throw InstallRefusal.io("cannot copy \(app): \(error.localizedDescription)") }
    }

    /// Leaves a gigabyte over, so the copy can't fill the Mac's disk.
    @_spi(Testing) public static func requireSpace(free: Int64?, size: Int64) throws {
        guard let free, free - 1_000_000_000 >= size else { throw InstallRefusal.notEnoughSpace("\(size) bytes to copy, \(free ?? 0) free") }
    }
}
