import Foundation
import Darwin
import UpdateSources

// Everything that runs `brew`. Patched never installs or removes Homebrew, never runs it as another account, never
// asks for a password for it, and runs one command at a time. Three jobs: telling Homebrew about an app Patched has just
// updated (below, and `UpdateInstaller.recordWithHomebrew`) or uninstalled (AppUninstall.swift), and the optional list of
// command-line packages.

/// The two Homebrew switches, and an organisation's override of each.
public enum HomebrewPreference: String, Sendable, CaseIterable {
    /// Keep Homebrew's records right after Patched updates an app that Homebrew installed. On unless switched off.
    case records = "HomebrewRecords"
    /// List updates for Homebrew's command-line packages. Off unless switched on.
    case packages = "HomebrewPackages"

    /// Both the managed-preference key and the user's own.
    public var key: String { rawValue }
    public var defaultValue: Bool { self == .records }

    public struct Value: Sendable, Equatable {
        public let isOn: Bool
        public let locked: Bool
        public init(isOn: Bool, locked: Bool) { self.isOn = isOn; self.locked = locked }
    }

    /// `stored` is the user's own choice, nil when never made. A managed value of the wrong type is off and locked:
    /// the organisation meant to control it, and off runs nothing.
    public func value(managed: ManagedPreferences = ManagedPreferences(), stored: Bool?) -> Value {
        switch managed.bool(key) {
        case .value(let forced): return Value(isOn: forced, locked: true)
        case .invalid: return Value(isOn: false, locked: true)
        case .notManaged: return Value(isOn: stored ?? defaultValue, locked: false)
        }
    }

    /// Read by application ID, so the app and the command line follow the same switch.
    public var stored: Bool? {
        if RealStateTripwire.isActive { return nil }
        return CFPreferencesCopyAppValue(key as CFString, SystemManagedPreferences.applicationID as CFString) as? Bool
    }
    public func store(_ value: Bool) {
        if RealStateTripwire.isActive { return }
        CFPreferencesSetAppValue(key as CFString, value as CFBoolean, SystemManagedPreferences.applicationID as CFString)
        CFPreferencesAppSynchronize(SystemManagedPreferences.applicationID as CFString)
    }
    public var isOn: Bool { value(stored: stored).isOn }
}

/// A Homebrew that this account may run.
public struct HomebrewInstallation: Sendable, Equatable {
    public let prefix: String
    /// Always `<prefix>/bin/brew`: never looked up in PATH.
    public let brew: String
    public init(prefix: String, brew: String) { self.prefix = prefix; self.brew = brew }

    public enum Search: Sendable, Equatable {
        case found(HomebrewInstallation)
        /// Homebrew is here but belongs to another account. Homebrew supports one owner, so Patched leaves it alone.
        case otherOwner(prefix: String)
        case notInstalled
    }

    public static func find(prefix: String, uid: uid_t = geteuid()) -> Search {
        let brew = prefix + "/bin/brew"
        var info = stat()
        // `brew` can be a symlink into Homebrew's own folder; what it leads to must be inside the prefix.
        guard stat(brew, &info) == 0, let real = FileSafety.realPath(brew), let root = FileSafety.realPath(prefix) else { return .notInstalled }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_mode & 0o111 != 0, real.hasPrefix(root + "/") else { return .notInstalled }
        // Never as root, and never a script that someone else could have changed.
        guard uid != 0, info.st_uid == uid else { return .otherOwner(prefix: prefix) }
        guard info.st_mode & 0o002 == 0 else { return .notInstalled }
        return .found(HomebrewInstallation(prefix: prefix, brew: brew))
    }
}

/// A command-line package with a newer version.
public struct HomebrewPackage: Sendable, Equatable, Identifiable {
    public let name: String
    public let installedVersion: String
    public let latestVersion: String
    /// Held back by the user with `brew pin`.
    public let isPinned: Bool
    public var id: String { name }
    public init(name: String, installedVersion: String, latestVersion: String, isPinned: Bool = false) {
        self.name = name; self.installedVersion = installedVersion; self.latestVersion = latestVersion; self.isPinned = isPinned
    }
}

public enum HomebrewFailure: Error, Sendable, Equatable {
    case notInstalled
    case otherOwner
    /// `brew` failed; its own last line.
    case failed(String)
}

/// What to do about Homebrew's record once the new version of an app is in place. Made before the app is quit.
public struct HomebrewRecordPlan: Sendable, Equatable {
    enum Step: Sendable, Equatable {
        /// Homebrew only rewrites its record: the app updates itself as far as Homebrew is concerned.
        case recordOnly
        /// Homebrew puts the same version in place again, from a download it has already checked.
        case reinstall
        /// Nothing safe to do; the update says so.
        case leaveStale
    }
    let installation: HomebrewInstallation
    let token: String
    let commandName: String
    let caskVersion: String
    let step: Step
}

public final class HomebrewService: @unchecked Sendable {
    /// The one used by the app and the command line. Under the test tripwire it finds no Homebrew.
    public static let system = HomebrewService()

    /// `brew` locks its own folders, but two at once only makes one of them fail.
    private let queue = DispatchQueue(label: "im.patched.homebrew")
    private let prefixes: [String]
    private let uid: uid_t
    private let home: String?
    private let host: HostEnvironment
    private let wantsRecords: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var refreshed: [String: Date] = [:]

    public init(prefixes: [String] = HomebrewInventory.systemPrefixes, uid: uid_t = geteuid(), home: String? = nil,
                environment: HostEnvironment = .current,
                wantsRecords: @escaping @Sendable () -> Bool = { HomebrewPreference.records.isOn },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.prefixes = prefixes; self.uid = uid; self.home = home ?? InstallerLocations.accountHome()
        self.host = environment; self.wantsRecords = wantsRecords; self.now = now
    }

    public func inventory() -> HomebrewInventory { HomebrewInventory.read(prefixes: prefixes) }
    var isKeepingRecords: Bool { wantsRecords() }
    func installation(at prefix: String) -> HomebrewInstallation.Search { HomebrewInstallation.find(prefix: prefix, uid: uid) }

    /// The first Homebrew this account may run, or why there is none.
    public func search() -> HomebrewInstallation.Search {
        var other: HomebrewInstallation.Search?
        for prefix in prefixes {
            switch HomebrewInstallation.find(prefix: prefix, uid: uid) {
            case .found(let installation): return .found(installation)
            case .otherOwner(let prefix): if other == nil { other = .otherOwner(prefix: prefix) }
            case .notInstalled: continue
            }
        }
        return other ?? .notInstalled
    }

    // MARK: Running brew

    enum Timeouts {
        static let query: TimeInterval = 60
        static let refresh: TimeInterval = 180
        static let cask: TimeInterval = 15 * 60
        /// A package can be built from source.
        static let packages: TimeInterval = 2 * 60 * 60
    }
    /// How long a refresh of Homebrew's lists is good for.
    static let refreshInterval: TimeInterval = 10 * 60

    /// A short, fixed environment. Homebrew reads the user's own settings files itself.
    func brewEnvironment(for installation: HomebrewInstallation) -> [String: String] {
        var values = ["PATH": installation.prefix + "/bin:" + installation.prefix + "/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
                      "LANG": "en_US.UTF-8",
                      // A step that needs an administrator fails straight away rather than asking for a password.
                      "SUDO_ASKPASS": "/usr/bin/false"]
        if let home { values["HOME"] = home }
        values["USER"] = NSUserName(); values["LOGNAME"] = NSUserName()
        for name in ["NO_AUTO_UPDATE", "NO_INSTALL_CLEANUP", "NO_ENV_HINTS", "NO_ANALYTICS", "NO_ASK", "NO_COLOR", "NO_EMOJI",
                     "NO_UPDATE_REPORT_NEW", "NO_AUTOREMOVE"] { values["HOMEBREW_" + name] = "1" }
        let own = ProcessInfo.processInfo.environment
        for name in ["http_proxy", "https_proxy", "all_proxy", "no_proxy", "HTTPS_PROXY", "ALL_PROXY", "TMPDIR"] {
            if let value = own[name] { values[name] = value }
        }
        return values
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }
    }

    /// Runs one command, after any that is already running. Cancelling the task stops the command.
    func run(_ installation: HomebrewInstallation, _ arguments: [String], timeout: TimeInterval) async -> ProcessRunner.Output {
        let cancelled = Flag(), environment = brewEnvironment(for: installation)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    if cancelled.isRaised {
                        continuation.resume(returning: .init(status: -1, timedOut: false, stdout: "", stderr: "", abortedBy: "cancelled")); return
                    }
                    continuation.resume(returning: ProcessRunner.run(homebrew: installation, arguments, environment: environment, timeout: timeout,
                                                                     watchdog: { cancelled.isRaised ? "cancelled" : nil }))
                }
            }
        } onCancel: { cancelled.raise() }
    }

    /// `brew update`, unless one succeeded in the last few minutes. A failure is not fatal: Homebrew then answers from
    /// the lists it has.
    @discardableResult func refresh(_ installation: HomebrewInstallation, force: Bool = false) async -> Bool {
        let last = lock.withLock { refreshed[installation.prefix] }
        if !force, let last, case let age = now().timeIntervalSince(last), age >= 0, age < Self.refreshInterval { return true }
        guard await run(installation, ["update", "--quiet"], timeout: Timeouts.refresh).succeeded else { return false }
        lock.withLock { refreshed[installation.prefix] = now() }
        return true
    }

    // MARK: Homebrew's record of an app

    /// The first Homebrew that records an app's own update without installing it again.
    static let firstRecordingVersion = "7.0.18"
    /// What a cask may do and still be put in place again by Homebrew. Nothing here needs an administrator or runs the
    /// developer's code. `zap` never runs on an upgrade.
    static let reinstallable: Set<String> = ["app", "binary", "manpage", "bash_completion", "zsh_completion", "fish_completion", "zap",
                                             "uninstall:quit", "uninstall:signal", "uninstall:on_upgrade"]

    /// Works out what Homebrew needs to be told about an app that is about to be updated. Runs while the app is still
    /// open and the verified download is still there. nil: Homebrew did not install it, or has nothing to correct.
    func plan(appAt path: String, newShort: String?, newBuild: String?, artifact: DownloadedArtifact) async -> HomebrewRecordPlan? {
        guard wantsRecords(), let record = inventory().record(forAppAt: path),
              case .found(let installation) = HomebrewInstallation.find(prefix: record.prefix, uid: uid) else { return nil }
        await refresh(installation)
        let info = await run(installation, ["info", "--json=v2", "--cask", record.commandName], timeout: Timeouts.query)
        guard info.succeeded, !Task.isCancelled,
              let answer = (try? JSONSerialization.jsonObject(with: Data(info.stdout.utf8))) as? [String: Any],
              let casks = answer["casks"] as? [[String: Any]], casks.count == 1,
              case let cask = HomebrewResolver.applyingVariation(casks[0], environment: host),
              cask["token"] as? String == record.token, record.tap == nil || cask["tap"] as? String == record.tap,
              cask["pinned"] as? Bool != true, cask["disabled"] as? Bool != true,
              let version = cask["version"] as? String, version != record.version,
              // Only ever the version Patched is installing. A cask that is behind or ahead is left for its own time.
              let raw = try? JSONSerialization.data(withJSONObject: cask),
              case .success(let offer) = HomebrewResolver.parse(raw, token: record.token, environment: host),
              SourceVersioning.matchesOffer(offer, short: newShort, build: newBuild) else { return nil }
        func make(_ step: HomebrewRecordPlan.Step) -> HomebrewRecordPlan {
            HomebrewRecordPlan(installation: installation, token: record.token, commandName: record.commandName, caskVersion: version, step: step)
        }
        let kinds = HomebrewArtifacts.kinds(cask["artifacts"]) ?? ["unknown"]
        // One app, and the one Patched is updating: under a new name or in another place Homebrew would leave two.
        let apps = HomebrewArtifacts.appNames(cask["artifacts"])
        let oneApp = apps.count == 1 && (apps[0] == path || apps[0] == (path as NSString).lastPathComponent)
        if cask["auto_updates"] as? Bool == true {
            // Homebrew does not nag about these, so when it cannot simply record the update there is nothing to say.
            guard oneApp, let brew = await self.version(installation),
                  VersionComparator.compare(brew, Self.firstRecordingVersion) != .orderedAscending else { return nil }
            return make(.recordOnly)
        }
        let dependencies = Set((cask["depends_on"] as? [String: Any] ?? [:]).keys)
        guard oneApp, let sha = offer.sha256, kinds.isSubset(of: Self.reinstallable),
              Self.linksStay(inside: installation.prefix, cask["artifacts"]),
              let recorded = record.uninstallKinds, recorded.isSubset(of: Self.reinstallable),
              dependencies.isSubset(of: ["macos", "arch"]) else { return make(.leaveStale) }
        if artifact.sha256Hex.lowercased() == sha { await seedCache(installation, record.commandName, with: artifact) }
        // Has Homebrew check the download (or fetch its own) now, so the app is closed for as short a time as possible.
        guard await run(installation, ["fetch", "--cask", record.commandName], timeout: Timeouts.cask).succeeded else { return make(.leaveStale) }
        return make(.reinstall)
    }

    /// Whether every command, manual page and completion goes in Homebrew's own folder. `brew info` gives the full path
    /// of each; one elsewhere, such as /usr/local/bin on Apple silicon, could need an administrator.
    static func linksStay(inside prefix: String, _ artifacts: Any?) -> Bool {
        (artifacts as? [[String: Any]] ?? []).allSatisfy { artifact in
            guard artifact["app"] == nil, let target = artifact["target"] as? String else { return true }
            return target.hasPrefix(prefix + "/") && FileSafety.lexicallyNormalised(target) == target
        }
    }

    private func version(_ installation: HomebrewInstallation) async -> String? {
        let output = await run(installation, ["--version"], timeout: Timeouts.query)
        guard output.succeeded, let line = output.stdout.split(separator: "\n").first, line.hasPrefix("Homebrew ") else { return nil }
        // "Homebrew 7.0.22" or "Homebrew 7.0.22-14-g0123abc".
        let number = line.dropFirst("Homebrew ".count).prefix { $0.isNumber || $0 == "." }
        return number.isEmpty ? nil : String(number)
    }

    /// Gives Homebrew the file Patched has already downloaded, so it need not fetch the same one. Homebrew checks its
    /// digest like any other download. Any problem just means Homebrew downloads its own.
    private func seedCache(_ installation: HomebrewInstallation, _ name: String, with artifact: DownloadedArtifact) async {
        let output = await run(installation, ["--cache", "--cask", name], timeout: Timeouts.query)
        let path = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard output.succeeded, let home, path.hasPrefix(home + "/Library/Caches/Homebrew/"), !path.contains("\n"),
              FileSafety.lexicallyNormalised(path) == path, !FileSafety.exists(path) else { return }
        let folder = (path as NSString).deletingLastPathComponent
        guard let info = FileSafety.lstatInfo(folder), FileSafety.isDirectory(info), info.st_uid == uid else { return }
        try? FileManager.default.copyItem(atPath: artifact.path, toPath: path)
    }

    /// Carries out a plan. Returns whether Homebrew now records the new version. The caller checks the app afterwards.
    func apply(_ plan: HomebrewRecordPlan) async -> Bool {
        let installation = plan.installation, name = plan.commandName
        switch plan.step {
        case .leaveStale: return false
        case .recordOnly:
            // Homebrew judges for itself whether the app is current. If it thinks not, it would install over it: stop.
            let outdated = await run(installation, ["outdated", "--cask", "--quiet", "--greedy-auto-updates", name], timeout: Timeouts.query)
            let listed = outdated.stdout.split(separator: "\n").contains { ($0.split(separator: "/").last ?? "") == plan.token }
            guard !outdated.timedOut, outdated.abortedBy == nil, !listed else { return false }
        case .reinstall: break
        }
        _ = await run(installation, ["upgrade", "--cask", name], timeout: Timeouts.cask)
        return HomebrewInventory.record(token: plan.token, prefix: installation.prefix)?.version == plan.caskVersion
    }

    // MARK: Command-line packages

    static func isValidPackageName(_ name: String) -> Bool {
        name.range(of: "^([A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/)?[A-Za-z0-9][A-Za-z0-9@+._-]{0,127}$", options: .regularExpression) != nil
    }

    private func usable() throws -> HomebrewInstallation {
        switch search() {
        case .found(let installation): return installation
        case .otherOwner: throw HomebrewFailure.otherOwner
        case .notInstalled: throw HomebrewFailure.notInstalled
        }
    }

    /// Packages Homebrew has a newer version of. `refreshing` asks Homebrew for new lists first.
    public func outdatedPackages(refreshing: Bool = true) async throws -> [HomebrewPackage] {
        let installation = try usable()
        if refreshing { await refresh(installation) }
        let output = await run(installation, ["outdated", "--json=v2", "--formula"], timeout: Timeouts.query)
        // Homebrew's exit code also says whether anything is outdated, so the answer itself decides.
        guard !output.timedOut, output.abortedBy == nil, let packages = Self.parseOutdated(output.stdout) else {
            throw HomebrewFailure.failed(output.summary)
        }
        return packages
    }

    static func parseOutdated(_ text: String) -> [HomebrewPackage]? {
        guard let answer = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let formulae = answer["formulae"] as? [[String: Any]] else { return nil }
        return formulae.compactMap { entry -> HomebrewPackage? in
            guard let name = entry["name"] as? String, isValidPackageName(name),
                  let latest = entry["current_version"] as? String, let installed = (entry["installed_versions"] as? [String])?.last else { return nil }
            return HomebrewPackage(name: name, installedVersion: installed, latestVersion: latest, isPinned: entry["pinned"] as? Bool == true)
        }
    }

    /// Updates the named packages, and whatever Homebrew decides they need.
    public func upgradePackages(_ names: [String]) async throws {
        let installation = try usable()
        guard !names.isEmpty, names.allSatisfy(Self.isValidPackageName) else { throw HomebrewFailure.failed("not a package name") }
        let output = await run(installation, ["upgrade", "--formula"] + names, timeout: Timeouts.packages)
        guard output.succeeded else { throw HomebrewFailure.failed(output.summary) }
    }
}

// MARK: - After an update

extension UpdateInstaller {
    /// Added to an update whose app Homebrew still lists at the old version. `PlainOutcomeText` translates it.
    public static let homebrewStaleNote = "Homebrew still lists the old version of this app"
    static let homebrewKeepPrefix = ".patched-homebrew-"

    /// Tells Homebrew about the version that is now in place, then checks the app again exactly as before: Homebrew may
    /// have put its own copy there. If anything about it is different, the copy Patched verified goes back. Called while
    /// the app is closed. Returns a note when Homebrew still has the old version; throws only if the app is damaged and
    /// cannot be put right.
    func recordWithHomebrew(_ plan: HomebrewRecordPlan?, target: InstallTarget, installed: BundleFacts) async throws -> String? {
        guard let homebrew, let plan else { return nil }
        let staleNote = plan.step == .recordOnly ? nil : Self.homebrewStaleNote
        guard plan.step != .leaveStale else { return staleNote }
        sweepHomebrewCopies(in: target.parent)
        let folder = target.parent + "/" + Self.homebrewKeepPrefix + UUID().uuidString, keep = folder + "/" + target.name
        do {
            try FileSafety.makeFreshPrivateDirectory(folder)
            if clonefile(target.path, keep, UInt32(CLONE_NOFOLLOW)) != 0 { try Unpacker.copyBundle(target.path, to: keep) }
        } catch {
            try? FileSafety.removeTree(folder, within: target.parent)
            return staleNote
        }
        let quarantined = Self.isQuarantined(target.path)
        let recorded = await homebrew.apply(plan)
        if !isStillVerified(target.path, target: target, installed: installed) || Self.isQuarantined(target.path) != quarantined {
            guard isStillVerified(keep, target: target, installed: installed) else {
                throw InstallRefusal.unresolved("Homebrew changed \(target.name) and the copy kept of it at \(keep) does not verify; nothing was deleted")
            }
            let code = FileSafety.exists(target.path) ? SwapEngine.swap(keep, target.path)
                : (renamex_np(keep, target.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno)
            guard code == 0 else {
                throw InstallRefusal.unresolved("Homebrew changed \(target.name) and it could not be put back (\(String(cString: strerror(code)))); the verified copy is at \(keep)")
            }
        }
        try? FileSafety.removeTree(folder, within: target.parent)
        return recorded ? nil : staleNote
    }

    private func isStillVerified(_ path: String, target: InstallTarget, installed: BundleFacts) -> Bool {
        guard let info = FileSafety.lstatInfo(path), FileSafety.isDirectory(info), (try? BundleFacts.read(bundleAt: path)) == installed,
              (try? verifier.verifySignature(ofBundleAt: path, teamID: target.teamID)) != nil else { return false }
        return (try? verifier.assessGatekeeper(ofBundleAt: path)) != nil
    }

    /// Homebrew marks what it installs as downloaded from the internet, which would make the next opening ask.
    private static func isQuarantined(_ path: String) -> Bool {
        getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// A copy left by a run that was cut short more than a day ago.
    private func sweepHomebrewCopies(in parent: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] where name.hasPrefix(Self.homebrewKeepPrefix) {
            let path = parent + "/" + name
            guard let info = FileSafety.lstatInfo(path), FileSafety.isDirectory(info), info.st_uid == uid,
                  Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 86_400 else { continue }
            try? FileSafety.removeTree(path, within: parent)
        }
    }
}
