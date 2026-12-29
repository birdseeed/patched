import Foundation
import Darwin
import Security
import UpdateSources

// Moving an app from the Mac App Store to its developer's own version, so Patched can keep it up to date
// (THREAT-MODEL.md, "Moving an app from the App Store").
//
// Some developers offer the same app in both places. A swap can cost someone something, so it is only ever:
// - one app at a time, chosen by the person at the Mac. Never Update All, an automatic run or a notification.
// - for an app on the short list below, compiled into both Patched and its admin helper. Each one was checked by hand:
//   free in the App Store, nothing bought there that the developer's version would not honour, and the same bundle ID
//   and Team ID in both places.
// - after both copies pass their checks on this Mac. Where the list says the app's data stays, the new copy must be able
//   to reach it: sandboxed, with every shared container the old copy has, and accepted by the old copy's own
//   designated requirement, which is how macOS decides that two copies are the same app.
// The app's data is never touched, and going back is an ordinary install from the App Store.

/// One app that can move.
public struct AppStoreSwap: Sendable, Equatable {
    /// What happens to the app's settings and documents.
    public enum DataOutcome: Sendable, Equatable {
        /// Both copies use the same sandbox container, so everything stays.
        case stays
        /// The developer's version keeps its data elsewhere: it starts fresh, and signing in brings the account back.
        case signInAgain
        /// As `signInAgain`, for an app with no account: only its settings start again.
        case settingsStartAgain
    }
    /// Something else a person should know first.
    public enum Caution: Sendable, Equatable {
        /// Telegram keeps secret chats on one device only, so signing in again does not bring them back.
        case secretChats
        /// Microsoft: a subscription bought through Apple may be tied to the App Store copy, not to a Microsoft account.
        case microsoftSubscription
    }
    public let name: String
    public let bundleID: String
    public let teamID: String
    /// The number in the app's App Store address, for the way back.
    public let appStoreID: Int
    public let source: SelfServiceEntry.Source
    public let data: DataOutcome
    public let caution: Caution?
    /// Both places number their builds alike, so a build tells which copy is newer when the versions look the same.
    public let sameBuildNumbers: Bool

    public init(name: String, bundleID: String, teamID: String, appStoreID: Int, source: SelfServiceEntry.Source, data: DataOutcome,
                caution: Caution? = nil, sameBuildNumbers: Bool = false) {
        self.name = name; self.bundleID = bundleID; self.teamID = teamID; self.appStoreID = appStoreID; self.source = source; self.data = data; self.caution = caution
        self.sameBuildNumbers = sameBuildNumbers
    }

    var catalogueEntry: SelfServiceEntry { SelfServiceEntry(name: name, teamID: teamID, bundleID: bundleID, source: source) }
}

public enum AppStoreSwapProblem: Sendable, Equatable {
    /// Not on the list, or not the app the list describes.
    case notOffered
    /// The developer's version is older than the App Store's.
    case older
    /// The new copy could not reach the old copy's data.
    case dataWouldNotCarryOver

    var code: String {
        switch self {
        case .notOffered: return "app_store_swap_not_offered"
        case .older: return "app_store_swap_older"
        case .dataWouldNotCarryOver: return "app_store_swap_data"
        }
    }
    var summary: String {
        switch self {
        case .notOffered: return "this app cannot be moved from the App Store"
        case .older: return "the developer's version is older than the App Store's"
        case .dataWouldNotCarryOver: return "the developer's version could not use the App Store copy's data"
        }
    }
}

public enum AppStoreSignature {
    /// Apple's marker for the certificate that signs apps sold in the Mac App Store.
    public static func requirement(bundleID: String) throws -> String {
        guard BundleFacts.isSafeBundleID(bundleID) else { throw InstallRefusal.cannotPinIdentity("bundle ID \(bundleID) is not usable") }
        return "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists and identifier \"\(bundleID)\""
    }
}

// MARK: Can the new copy use the old one's data?

/// The entitlements that decide where an app's data lives and what it can reach.
public struct SandboxFacts: Sendable, Equatable {
    public var sandboxed: Bool
    /// App groups, keychain groups and iCloud containers.
    public var shared: Set<String>
    public init(sandboxed: Bool, shared: Set<String> = []) { self.sandboxed = sandboxed; self.shared = shared }

    static let sharedKeys = ["com.apple.security.application-groups", "keychain-access-groups",
                             "com.apple.developer.icloud-container-identifiers", "com.apple.developer.ubiquity-container-identifiers",
                             "com.apple.developer.ubiquity-kvstore-identifier"]

    public init(entitlements: [String: Any]) {
        sandboxed = entitlements["com.apple.security.app-sandbox"] as? Bool == true
        shared = []
        for key in Self.sharedKeys {
            let values = entitlements[key] as? [String] ?? (entitlements[key] as? String).map { [$0] } ?? []
            // The kind is kept, so a keychain group never stands in for an app group of the same name.
            for value in values { shared.insert(key + "=" + value) }
        }
    }
}

/// Reads two bundles that have already passed their signature checks. Behind a seam for checks.
public protocol AppStoreSwapProbing: Sendable {
    func sandbox(ofBundleAt path: String) -> SandboxFacts?
    /// Whether macOS would treat `new` as the same app as `old`: it meets `old`'s designated requirement.
    func isSameApp(_ new: String, as old: String) -> Bool
}

public struct SystemAppStoreSwapProbe: AppStoreSwapProbing {
    public init() {}

    private func code(_ path: String) -> SecStaticCode? {
        var code: SecStaticCode?
        return SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess ? code : nil
    }

    public func sandbox(ofBundleAt path: String) -> SandboxFacts? {
        guard let code = code(path) else { return nil }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess, let dictionary = info as? [String: Any] else { return nil }
        return SandboxFacts(entitlements: dictionary[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:])
    }

    public func isSameApp(_ new: String, as old: String) -> Bool {
        guard let oldCode = code(old), let newCode = code(new) else { return false }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(oldCode, [], &requirement) == errSecSuccess, let requirement else { return false }
        return SecStaticCodeCheckValidity(newCode, [], requirement) == errSecSuccess
    }
}

public enum AppStoreSwapRules {
    /// Versions are compared as people see them: the two channels often number the same release's builds differently.
    public static func requireNotOlder(new: String?, old: String?) throws {
        guard HelperPolicy.compare(new, old) != .orderedAscending else {
            throw InstallRefusal.appStoreSwap(.older, "\(new ?? "?") is older than \(old ?? "?")")
        }
    }

    /// The same, for two copies that are both here, so their builds count too where the list says they can be compared.
    static func requireNotOlder(new: BundleFacts, old: BundleFacts, swap: AppStoreSwap) throws {
        try requireNotOlder(new: new.shortVersion, old: old.shortVersion)
        if swap.sameBuildNumbers { try requireNotOlder(new: new.build, old: old.build) }
    }

    /// The installed version in the form the offer uses, so an older download is refused before it is fetched.
    public static func installedVersion(_ installed: BundleFacts, comparableTo offer: UpdateOffer, swap: AppStoreSwap) -> String? {
        guard swap.sameBuildNumbers else { return installed.shortVersion }
        return SourceVersioning.bundleVersion(short: installed.shortVersion, build: installed.build, against: offer.displayVersion,
                                              source: offer.source)
    }

    public static func requireDataCarriesOver(old: String, new: String, probe: any AppStoreSwapProbing) throws {
        func refuse(_ why: String) -> InstallRefusal { .appStoreSwap(.dataWouldNotCarryOver, why) }
        guard let before = probe.sandbox(ofBundleAt: old), let after = probe.sandbox(ofBundleAt: new) else {
            throw refuse("cannot read what the two copies may use")
        }
        guard before.sandboxed, after.sandboxed else { throw refuse("the two copies keep their data in different places") }
        let lost = before.shared.subtracting(after.shared).sorted()
        guard lost.isEmpty else { throw refuse("the new copy has no access to " + lost.joined(separator: ", ")) }
        guard probe.isSameApp(new, as: old) else { throw refuse("macOS would not treat the two copies as the same app") }
    }
}

extension SwapEngine {
    func verifyOldAppStoreCopy(_ path: String, _ journal: TransactionJournal) throws {
        let facts = try BundleFacts.read(bundleAt: path)
        guard facts.bundleID == journal.bundleID, facts.shortVersion == journal.oldShortVersion, facts.build == journal.oldBuild else {
            throw InstallRefusal.versionMismatch("\(path) is not the App Store copy that was installed")
        }
        try verifier.verifyAppStoreSignature(ofBundleAt: path, bundleID: journal.bundleID, teamID: journal.teamID)
    }
}

// MARK: Patched's side

extension UpdateInstaller {
    /// The list entry for the App Store copy at `path`, or nil when it cannot move. Cheap and read-only: for menus.
    public static func appStoreSwap(forAppAt path: String, bundleID: String?, in swaps: [AppStoreSwap] = AppStoreSwaps.all) -> AppStoreSwap? {
        guard let bundleID, let swap = swaps.first(where: { $0.bundleID == bundleID }), (try? HelperPolicy.checkTarget(path)) != nil,
              FileSafety.exists(path + "/Contents/_MASReceipt") else { return nil }
        return swap
    }

    /// Replaces the App Store copy at `appPath` with the developer's own version. Only for a person's own choice of this
    /// one app. Always through the admin helper, because App Store apps belong to the system. `progress` hears about the
    /// download, then checking it, then the replacement.
    public func moveFromAppStore(_ swap: AppStoreSwap, appAt appPath: String, quitIfRunning: Bool, fetcher: any HTTPFetching,
                                 environment: HostEnvironment = .current,
                                 probe: any AppStoreSwapProbing = SystemAppStoreSwapProbe(),
                                 progress: UpdateProgressHandler? = nil) async throws -> InstallReport {
        guard adminPath?.helperActive == true, let helper = adminPath?.helper, let consent = adminConsent(nil, packages: false) else {
            throw InstallRefusal.adminReplaceUnavailable("the admin helper is not turned on")
        }
        let target = try inspectAppStoreCopy(swap, at: appPath)
        let offer: UpdateOffer
        switch await SelfServiceResolver.resolve(swap.catalogueEntry, fetcher: fetcher, environment: environment) {
        case .success(let found): offer = found
        case .failure(let reason):
            throw InstallRefusal.download("could not find the latest version of \(swap.name): \(reason.message)")
        }
        // Before anything is downloaded.
        try AppStoreSwapRules.requireNotOlder(new: offer.displayVersion,
                                              old: AppStoreSwapRules.installedVersion(target.facts, comparableTo: offer, swap: swap))
        guard [.zip, .dmg, .pkg].contains(offer.format), offer.packageInDiskImage == nil else { throw InstallRefusal.unsupportedFormat(offer.format.rawValue) }

        let lock = try begin(target)
        defer { withExtendedLifetime(lock) {} }
        if !quitIfRunning { _ = try await ensureNotRunning(target, quit: false) }
        var initial = privilegedJournal(.update, target: target, format: offer.format)
        initial.fromAppStore = true
        return try await cleaningUp(initial) { journal in
            try engine.write(&journal)
            try FileSafety.makeFreshPrivateDirectory(journal.downloadDir!)
            try makePrivilegedStaging(journal, target: target)
            let artifact = try await download(offer, into: journal.downloadDir!, progress: progress)
            progress?(.verifying)
            // No offer here: that would insist on a newer version, and the same version is fine for a move.
            let staged = offer.format == .pkg
                ? try stageFromPackage(artifact.path, target: target, stagingDir: journal.stagingDir, packages: consent.path.packages)
                : try stageAndVerify(artifact: artifact.path, format: offer.format, target: target, offer: nil,
                                     stagingDir: journal.stagingDir, mountPoint: journal.mountPoint)
            guard SourceVersioning.matchesOffer(offer, short: staged.shortVersion, build: staged.build) else {
                throw InstallRefusal.versionMismatch("the source offers \(offer.displayVersion), the download contains \(InstallTarget.versionText(staged.shortVersion, staged.build))")
            }
            try AppStoreSwapRules.requireNotOlder(new: staged, old: target.facts, swap: swap)
            if let minimum = staged.minimumSystemVersion, VersionComparator.compare(environment.osVersion, minimum) == .orderedAscending {
                throw InstallRefusal.needsNewerMacOS(minimum)
            }
            // Not offered where Patched is managed; this holds whoever asks.
            if let policy = appPolicies().hold(bundleID: swap.bundleID, version: staged.shortVersion ?? staged.build ?? "") {
                throw InstallRefusal.heldByOrganisation(policy.refusalDetail)
            }
            guard !FileSafety.exists(journal.stagedBundlePath + "/Contents/_MASReceipt") else {
                throw InstallRefusal.appStoreManaged("the download is itself an App Store copy")
            }
            if swap.data == .stays {
                try AppStoreSwapRules.requireDataCarriesOver(old: target.path, new: journal.stagedBundlePath, probe: probe)
            }
            journal.newIdentity = FileSafety.directoryIdentity(journal.stagedBundlePath)
            journal.newShortVersion = staged.shortVersion
            journal.newBuild = staged.build
            try FileSafety.removeTree(journal.downloadDir!, within: locations.downloads)
            progress?(.installing)
            return try await privilegedCommit(&journal, target: target, staged: staged, status: .movedFromAppStore,
                                              quit: quitIfRunning, consent: consent,
                                              replacer: HelperAppStoreReplacer(helper: helper))
        }
    }

    /// Stages the app inside a developer's installer package, without running the package: none of its scripts, and none of
    /// the other things it would install. The package must be the developer's own and notarised before it is opened, and
    /// then the app must pass every check that an app from a zip or a disk image does.
    private func stageFromPackage(_ package: String, target: InstallTarget, stagingDir: String,
                                  packages: any PackageVerifying) throws -> BundleFacts {
        try packages.verifyPackage(at: package, teamID: target.teamID)
        let staged = stagingDir + "/" + target.name, expanded = stagingDir + "/expanded"
        let downloadBytes = Int64(FileSafety.lstatInfo(package)?.st_size ?? 0)
        try unpackBudget.preflight(volume: stagingDir, downloadBytes: downloadBytes)
        try Unpacker.expandPackage(package, into: expanded, budget: unpackBudget, downloadBytes: downloadBytes)
        let chosen = try BundleSelector.select(inExpandedPackage: expanded, bundleID: target.facts.bundleID)
        guard rename(chosen, staged) == 0 else { throw InstallRefusal.io("cannot move the unpacked app into place") }
        try FileSafety.removeTree(expanded, within: stagingDir)
        Unpacker.removeFinderData(in: staged)
        return try verifyStaged(staged, target: target, offer: nil)
    }

    /// The installed copy must be the app the list names, really from the App Store.
    private func inspectAppStoreCopy(_ swap: AppStoreSwap, at appPath: String) throws -> InstallTarget {
        guard FileSafety.exists(appPath + "/Contents/_MASReceipt") else {
            throw InstallRefusal.appStoreSwap(.notOffered, "\(appPath) is not from the App Store")
        }
        let target = try inspect(appPath: appPath, format: nil, allowAdmin: true)
        guard target.facts.bundleID == swap.bundleID, target.teamID == swap.teamID else {
            throw InstallRefusal.appStoreSwap(.notOffered, "\(target.facts.bundleID) from \(target.teamID) is not \(swap.name)")
        }
        try verifier.verifyAppStoreSignature(ofBundleAt: appPath, bundleID: swap.bundleID, teamID: swap.teamID)
        return target
    }
}

/// `PrivilegedReplacing` for a move. Its session is its own type, so the backup is never marked as one the helper can roll
/// back to.
struct HelperAppStoreReplacer: PrivilegedReplacing {
    let helper: any PrivilegedHelperServing
    func authorize() async throws -> any PrivilegedReplacementSession {
        guard helper.isActive else { throw InstallRefusal.adminReplaceUnavailable("the admin helper is not turned on") }
        return HelperAppStoreSession(helper: helper)
    }
}

final class HelperAppStoreSession: PrivilegedReplacementSession, @unchecked Sendable {
    private let helper: any PrivilegedHelperServing
    private let lock = NSLock()
    private var moved = false
    init(helper: any PrivilegedHelperServing) { self.helper = helper }

    /// The first replacement is the move; a second one puts the App Store copy back after a failed check.
    func replaceItem(at target: String, withItemAt replacement: String) async throws {
        let restoring = lock.withLock { () -> Bool in defer { moved = true }; return moved }
        if restoring { try await helper.restoreAppStoreApplication(at: target, toBundleAt: replacement) }
        else { try await helper.replaceAppStoreApplication(at: target, withStagedBundleAt: replacement) }
        try? FileSafety.removeTree(replacement, within: (replacement as NSString).deletingLastPathComponent)
    }
}

// MARK: The helper's side

/// What the helper took out in the last hour, so that it can put exactly that back. In memory only.
final class AppStoreMoveMemory: @unchecked Sendable {
    struct Move { let digest: String; let installed: FileSafety.Identity; let bundleID: String; let teamID: String; let at: Date }
    private let lock = NSLock()
    private var moves: [String: Move] = [:]
    func remember(_ target: String, _ move: Move) { lock.withLock { moves[target] = move } }
    func forget(_ target: String) { lock.withLock { _ = moves.removeValue(forKey: target) } }
    func recent(_ target: String, now: Date = Date()) -> Move? {
        lock.withLock { moves[target].flatMap { now.timeIntervalSince($0.at) < HelperPolicy.restoreWindow ? $0 : nil } }
    }
}

extension HelperPolicy {
    /// The helper believes its own list, never the caller: which app this is comes from the installed copy.
    public static func checkAppStoreSwap(bundleID: String, teamID: String?, in swaps: [AppStoreSwap]) throws -> AppStoreSwap {
        guard let swap = swaps.first(where: { $0.bundleID == bundleID }), swap.teamID == teamID else {
            throw InstallRefusal.appStoreSwap(.notOffered, "\(bundleID) is not on the admin helper's list")
        }
        return swap
    }
}

extension HelperService {
    private func checkStaged(_ staged: String, caller: uid_t) throws {
        try HelperPolicy.checkSource(staged, suffix: ".app")
        try FileSafety.requireNoSymlinks(staged)
        guard let info = FileSafety.lstatInfo(staged), FileSafety.isDirectory(info), info.st_uid == caller else {
            throw InstallRefusal.unsafePath("\(staged) is not an app folder belonging to the caller")
        }
    }

    private func installedFolder(_ target: String) throws -> (info: stat, identity: FileSafety.Identity) {
        try HelperPolicy.checkTarget(target)
        try FileSafety.requireNoSymlinks(target)
        guard let info = FileSafety.lstatInfo(target), FileSafety.isDirectory(info), let identity = FileSafety.directoryIdentity(target) else {
            throw InstallRefusal.bundleNotFound("\(target) is not an app folder")
        }
        try FileSafety.requireNoImmutableFlags(target)
        return (info, identity)
    }

    public func replaceAppStoreApplication(at target: String, withStagedBundleAt staged: String, caller: uid_t) throws {
        try exclusive {
            try checkStaged(staged, caller: caller)
            let (info, identity) = try installedFolder(target)
            guard FileSafety.exists(target + "/Contents/_MASReceipt") else {
                throw InstallRefusal.appStoreSwap(.notOffered, "\(target) is not from the App Store")
            }
            let old = try BundleFacts.read(bundleAt: target)
            let swap = try HelperPolicy.checkAppStoreSwap(bundleID: old.bundleID,
                                                          teamID: CodeSigningIdentity.teamID(ofBundleAt: URL(fileURLWithPath: target)),
                                                          in: appStoreSwaps)
            // It must really be the App Store's copy, or its version says nothing.
            try verifier.verifyAppStoreSignature(ofBundleAt: target, bundleID: swap.bundleID, teamID: swap.teamID)

            let work = try HelperLocations.freshWorkFolder()
            defer { HelperLocations.remove(work) }
            let copy = try ownCopy(of: staged, for: target, in: work, owner: info.st_uid, group: info.st_gid, device: identity.device)
            try FileSafety.requireContainedSymlinks(copy)
            let new = try BundleFacts.read(bundleAt: copy)
            guard new.bundleID == swap.bundleID else { throw InstallRefusal.signatureInvalid("the new app is \(new.bundleID), not \(swap.bundleID)") }
            try verifier.verifySignature(ofBundleAt: copy, teamID: swap.teamID)
            try verifier.assessGatekeeper(ofBundleAt: copy)
            try AppStoreSwapRules.requireNotOlder(new: new, old: old, swap: swap)
            guard let installed = FileSafety.directoryIdentity(copy) else { throw InstallRefusal.io("cannot read \(copy)") }

            try swapIntoPlace(target, from: work, replacing: identity) {
                try verifier.verifySignature(ofBundleAt: target, teamID: swap.teamID)
            }
            // The App Store copy is at `copy` now, where only root can change it. An earlier rollback record is about a
            // version that is gone.
            ledger.remove(target)
            appStoreMoves.forget(target)
            if let digest = try? BundleDigest.sha256Hex(ofTreeAt: copy) {
                appStoreMoves.remember(target, .init(digest: digest, installed: installed, bundleID: swap.bundleID, teamID: swap.teamID, at: Date()))
            }
        }
    }

    /// Only straight after a move, only while the app it put there is still there, and only the exact files it took out.
    public func restoreAppStoreApplication(at target: String, toBundleAt staged: String, caller: uid_t) throws {
        try exclusive {
            try checkStaged(staged, caller: caller)
            let (info, identity) = try installedFolder(target)
            guard let move = appStoreMoves.recent(target), move.installed == identity else {
                throw InstallRefusal.appStoreSwap(.notOffered, "the admin helper has not just moved \(target) from the App Store")
            }
            let work = try HelperLocations.freshWorkFolder()
            defer { HelperLocations.remove(work) }
            let copy = try ownCopy(of: staged, for: target, in: work, owner: info.st_uid, group: info.st_gid, device: identity.device)
            guard try BundleDigest.sha256Hex(ofTreeAt: copy) == move.digest else {
                throw InstallRefusal.signatureInvalid("this is not exactly the App Store copy the admin helper replaced")
            }
            try verifier.verifyAppStoreSignature(ofBundleAt: copy, bundleID: move.bundleID, teamID: move.teamID)
            try swapIntoPlace(target, from: work, replacing: identity) {
                try verifier.verifyAppStoreSignature(ofBundleAt: target, bundleID: move.bundleID, teamID: move.teamID)
            }
            appStoreMoves.forget(target)
        }
    }
}
