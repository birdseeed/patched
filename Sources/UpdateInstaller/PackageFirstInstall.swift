import Foundation
import Darwin
import UpdateSources

// Installing a catalogue app that its developer offers only as an installer package (THREAT-MODEL.md, "New apps from a
// package"). A package's scripts run as root and there is no installed app to compare it with, so:
// - Only Patched's own signed install catalogue can name one. An organisation's list can't.
// - The helper reads the pins (Team ID, bundle ID, the app's name in /Applications) from that list itself, after
//   checking its signature with the key compiled into it. It never takes them from the caller.
// - An administrator approves each one in macOS's own password prompt, and the helper checks that grant with macOS.
// - The package gets every check an update's package gets, and nothing may be at the app's place already.

extension HelperPolicy {
    /// The app `bundleID` in the signed list, and where its package puts it: straight into /Applications.
    public static func catalogueApp(_ bundleID: String, in list: SignedInstallCatalogue, now: Date = Date(),
                                    publicKeyBase64: String = CuratedCatalogue.publicKeyBase64) throws -> (teamID: String, target: String, packageID: String) {
        let found = try cataloguePackage(bundleID, in: list, now: now, publicKeyBase64: publicKeyBase64)
        return (found.app.teamID, found.target, found.app.packageID ?? bundleID)
    }

    /// The whole entry for `bundleID`, once the list's signature, date and format are checked, and the app's place.
    static func cataloguePackage(_ bundleID: String, in list: SignedInstallCatalogue, now: Date,
                                 publicKeyBase64: String) throws -> (app: InstallCatalogue.App, target: String) {
        let catalogue: InstallCatalogue
        do { catalogue = try list.verified(now: now, publicKeyBase64: publicKeyBase64) }
        catch { throw InstallRefusal.cannotPinIdentity("the install catalogue can't be used: \(error)") }
        guard let app = catalogue.apps.first(where: { $0.bundleID == bundleID }) else {
            throw InstallRefusal.cannotPinIdentity("\(bundleID) is not in the install catalogue")
        }
        guard let name = app.packageApp else {
            throw InstallRefusal.unsupportedFormat("the install catalogue lists \(app.name) without an installer package")
        }
        let target = applicationsRoot + "/" + name
        try checkTarget(target)
        return (app, target)
    }

    /// Whether a package may update the installed app, judged by the versions it names. `teamID`, `target` and `installed`
    /// are the helper's own reading of the installed app, whose Team ID the package is already known to be signed by.
    ///
    /// A package that names the app's bundle ID is judged by that alone, and `list` isn't looked at. One that names only
    /// itself (Zoom's) needs Patched's signed install catalogue to say that its identifier is this app's package: the same
    /// bundle ID, Team ID and place in /Applications. Without such an entry it is refused, as is one that names nothing.
    public static func checkUpdate(of installed: BundleFacts, teamID: String, at target: String,
                                   distribution: PackageDistribution.Versions, components: [String],
                                   packageRefs: (String) -> [String], list: SignedInstallCatalogue?, now: Date = Date(),
                                   publicKeyBase64: String = CuratedCatalogue.publicKeyBase64) throws {
        func older(_ version: String) -> InstallRefusal {
            .packageVersionMismatch("the package holds \(installed.bundleID) \(version), older than the installed \(installed.shortVersion ?? "?")")
        }
        let named = versionsToCheck(distribution: distribution, components: components)
        guard named.isEmpty else {
            // None of the versions it holds may be older than the installed app: no downgrades.
            for version in named where isDowngrade(packageVersion: version, installedShort: installed.shortVersion) { throw older(version) }
            return
        }
        func unnamed(_ why: String) -> InstallRefusal {
            .packageVersionMismatch("the package does not say which version of \(installed.bundleID) it installs\(why)")
        }
        guard let list else { throw unnamed("") }
        let listed: (app: InstallCatalogue.App, target: String)
        do { listed = try cataloguePackage(installed.bundleID, in: list, now: now, publicKeyBase64: publicKeyBase64) }
        catch { throw unnamed(" (\((error as? InstallRefusal)?.message ?? "\(error)"))") }
        guard let packageID = listed.app.packageID, listed.app.teamID == teamID, listed.target == target else {
            throw unnamed(", and the install catalogue doesn't list it for \(target) signed by \(teamID)")
        }
        let versions = packageRefs(packageID)
        guard !versions.isEmpty else { throw unnamed(", or carry \(packageID)") }
        // Exact numbers only. Zoom's short version is "7.3.0 (93366)" and its package's "7.3.0.93366", so the build counts too.
        guard let floor = comparableVersion(installed) else {
            throw unnamed(", and the installed app has no version to compare it with")
        }
        for version in versions {
            guard let order = SourceVersioning.numericCompare(version, floor) else { throw unnamed(", in numbers that can be compared") }
            if order == .orderedAscending { throw older(version) }
        }
    }

    /// The installed app's fullest all-numeric version: its build where that continues its short version, otherwise the
    /// short version. nil when they aren't numbers, or when the build disagrees with one in the short version's brackets.
    static func comparableVersion(_ installed: BundleFacts) -> String? {
        guard let short = installed.shortVersion.map({ SourceVersioning.withoutBracketedBuild($0, build: installed.build) }),
              SourceVersioning.numericCompare(short, short) != nil else { return nil }
        if let build = installed.build, SourceVersioning.fullOrRefined(build, of: short) { return build }
        return short
    }

    static func requireAbsent(_ target: String) throws {
        switch FileSafety.pathState(target) {
        case .absent: return
        case .present: throw InstallRefusal.destinationExists("\(target) already exists")
        case .unknown(let code): throw InstallRefusal.io("cannot tell whether \(target) exists: \(String(cString: strerror(code)))")
        }
    }
}

// MARK: The helper's side

extension HelperService {
    /// Installs the catalogue app `bundleID` from the package at `package`. `list` is the install catalogue exactly as it
    /// was signed. `grant` is the external form of an authorization that an administrator approved; it is checked first,
    /// so without one a caller learns nothing and nothing is copied.
    public func installCatalogueApp(_ bundleID: String, fromPackageAt package: String, list: SignedInstallCatalogue,
                                    grant: Data, caller: uid_t) throws {
        try exclusive {
            try grants.check(grant)
            try checkPackageSource(package)
            let app = try HelperPolicy.catalogueApp(bundleID, in: list)
            try HelperPolicy.requireAbsent(app.target)
            let work = try HelperLocations.freshWorkFolder()
            defer { HelperLocations.remove(work) }
            let copy = try ownPackage(package, in: work, teamID: app.teamID, caller: caller)
            // It must say that it installs this app, not only something else by the same developer.
            _ = try packageVersions(copy, bundleID: app.packageID, in: work)
            // Copying and checking a big package takes a while.
            try HelperPolicy.requireAbsent(app.target)
            ledger.remove(app.target)
            try runInstaller(copy)
            guard FileSafety.exists(app.target) else { throw InstallRefusal.installerFailed("the package did not install \(app.target)") }
        }
    }
}

// MARK: Patched's side

/// The versions of one app that a package's `<bundle>` entries name, each with its build. With `packageID`, the version of
/// the part with that identifier instead. Homebrew lists some apps by
/// their build (Microsoft's), so both are needed to tell whether a package holds the version on offer.
public enum PackagedBundles {
    public struct Version: Sendable, Equatable {
        public let short: String
        public let build: String?
        public init(short: String, build: String?) { self.short = short; self.build = build }
    }

    /// From the Distribution and each component's PackageInfo in an expanded package, read as `PackageDistribution` reads them.
    public static func versions(expandedAt folder: String, bundleID: String, packageID: String? = nil) -> [Version] {
        let children = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let components = children.sorted().prefix(64).filter { $0.lowercased().hasSuffix(".pkg") }.map { folder + "/" + $0 + "/PackageInfo" }
        var found: [Version] = []
        for file in [folder + "/Distribution", folder + "/PackageInfo"] + components {
            guard let data = try? PackageDistribution.readFile(file) else { continue }
            let collector = Collector(bundleID: bundleID, packageID: packageID), parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = collector
            if parser.parse() { for version in collector.found where !found.contains(version) { found.append(version) } }
        }
        return found
    }

    private final class Collector: NSObject, XMLParserDelegate {
        let bundleID: String, packageID: String?
        var found: [Version] = []
        init(bundleID: String, packageID: String?) { self.bundleID = bundleID; self.packageID = packageID }
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            func value(_ key: String) -> String? {
                attributes[key].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            if let packageID {
                guard name == "pkg-ref", attributes["id"] == packageID, let version = value("version") else { return }
                found.append(Version(short: version, build: nil))
                return
            }
            guard name == "bundle", attributes["id"] == bundleID, let short = value("CFBundleShortVersionString") else { return }
            found.append(Version(short: short, build: value("CFBundleVersion")))
        }
    }
}

extension UpdateInstaller {
    /// Whether a catalogue app that comes as a package can be installed now.
    public var canInstallPackages: Bool { adminPath.map { $0.helperActive && $0.allowsPackages } ?? false }

    /// Finds the newest version of a catalogue app that comes as a package, checks the package, asks for an
    /// administrator's approval and has the helper install it. It can be cancelled until `.installing`. A dry run stops
    /// before asking, and doesn't need the helper.
    public func installPackageFromCatalogue(_ entry: SelfServiceEntry, list: SignedInstallCatalogue, fetcher: any HTTPFetching,
                                            environment: HostEnvironment = .current, prompt: String, dryRun: Bool = false,
                                            progress: UpdateProgressHandler? = nil) async throws -> FreshInstallReport {
        try Task.checkCancellation()
        let offer: UpdateOffer
        switch await SelfServiceResolver.resolve(entry, fetcher: fetcher, environment: environment) {
        case .success(let found): offer = found
        case .failure(let reason):
            try Task.checkCancellation()
            throw InstallRefusal.notInstallable("could not find the latest version of \(entry.name): \(reason.message)")
        }
        return try await installPackage(entry, offer: offer, list: list, prompt: prompt, dryRun: dryRun, progress: progress)
    }

    private static func text(_ versions: [PackagedBundles.Version]) -> String {
        versions.map { InstallTarget.versionText($0.short, $0.build) }.joined(separator: ", ")
    }

    /// `root` is /Applications, except in checks.
    public func installPackage(_ entry: SelfServiceEntry, offer: UpdateOffer, list: SignedInstallCatalogue, prompt: String,
                               root: String = HelperPolicy.applicationsRoot, dryRun: Bool = false,
                               progress: UpdateProgressHandler? = nil) async throws -> FreshInstallReport {
        try Task.checkCancellation()
        guard let bundleID = entry.bundleID, BundleFacts.isSafeBundleID(bundleID), let name = entry.packageApp,
              SelfServiceDestination.isPlainAppName(name) else {
            throw InstallRefusal.unsupportedFormat("\(entry.name) is not listed with an installer package")
        }
        guard TeamIdentifier.isValid(entry.teamID) else {
            throw InstallRefusal.cannotPinIdentity("the catalogue's Team ID \"\(entry.teamID)\" is not a valid Apple Team ID")
        }
        guard canInstallPackages || dryRun, let path = adminPath, let helper = path.helper else {
            throw InstallRefusal.adminReplaceUnavailable("the admin helper is not turned on")
        }
        guard offer.source == entry.source.updateSource else {
            throw InstallRefusal.notInstallable("the offer did not come from \(entry.name)'s catalogue source")
        }
        // Some addresses don't say what they serve; the package check does.
        guard offer.installsPackage || offer.format == .unknown else { throw InstallRefusal.unsupportedFormat(offer.format.rawValue) }
        if let policy = appPolicies().stopsFirstInstall(bundleID: bundleID, version: offer.displayVersion) {
            throw InstallRefusal.heldByOrganisation(policy.refusalDetail)
        }
        let target = root + "/" + name
        try HelperPolicy.requireAbsent(target)
        try locations.prepare()
        let lock = try AppLock(directory: locations.transactions, bundleID: Self.selfServiceLock)
        let appLock = try AppLock(directory: locations.transactions, bundleID: bundleID)
        defer { withExtendedLifetime((lock, appLock)) {} }
        try refuseUnfinishedForFreshInstall(bundleID: bundleID, targetPath: target, excluding: nil)

        let id = UUID().uuidString
        let now = TransactionJournal.now()
        // The journal stays at `staging`: Patched itself never puts anything at the target, so recovery only ever has its
        // own temporary folders to remove.
        var initial = TransactionJournal(
            id: id, kind: .freshInstall, phase: .staging, bundleID: bundleID, teamID: entry.teamID, targetPath: target,
            stagingDir: engine.privilegedStagingDir(id: id), downloadDir: locations.downloads + "/" + id,
            mountPoint: offer.packageInDiskImage != nil ? locations.downloads + "/" + id + "/mnt" : nil,
            createdAt: now, updatedAt: now)
        initial.privileged = true
        initial.destinationRoot = root
        return try await cleaningUp(initial) { journal in
            try engine.write(&journal)
            try FileSafety.makeFreshPrivateDirectory(journal.downloadDir!)
            var artifact = try await download(offer, into: journal.downloadDir!, progress: progress)
            progress?(.verifying)
            try Task.checkCancellation()
            if let package = offer.packageInDiskImage, let mountPoint = journal.mountPoint {
                artifact = try packageFromDiskImage(artifact.path, named: package, mountPoint: mountPoint, into: journal.downloadDir!)
            } else if offer.format == .unknown {
                // The helper accepts only a file that says it is a package.
                let named = journal.downloadDir! + "/artifact.pkg"
                guard rename(artifact.path, named) == 0 else { throw InstallRefusal.io("cannot rename the download") }
                artifact = DownloadedArtifact(path: named, byteCount: artifact.byteCount, sha256Hex: artifact.sha256Hex, sha512: artifact.sha512)
            }
            guard chmod(artifact.path, 0o400) == 0 else { throw InstallRefusal.io("cannot make the package read-only") }
            // The helper repeats these on its own copy. Here they come before anyone is asked for a password.
            try path.packages.verifyPackage(at: artifact.path, teamID: entry.teamID)
            let scratch = journal.downloadDir! + "/distribution"
            try FileSafety.makeFreshPrivateDirectory(scratch)
            // A component package has no Distribution; its PackageInfo is still read.
            _ = try? path.distributions.distribution(ofPackageAt: artifact.path, scratch: scratch)
            let versions = PackagedBundles.versions(expandedAt: scratch + "/expanded", bundleID: bundleID, packageID: entry.packageID)
            try FileSafety.removeTree(scratch, within: locations.downloads)
            guard !versions.isEmpty else {
                throw InstallRefusal.packageVersionMismatch("the package does not say which version of \(bundleID) it installs")
            }
            guard versions.contains(where: { SourceVersioning.matchesOffer(offer, short: $0.short, build: $0.build ?? offer.buildVersion) }) else {
                throw InstallRefusal.packageVersionMismatch("the package holds \(Self.text(versions)), not \(offer.displayVersion)")
            }
            if dryRun {
                let left = try engine.settle(&journal, then: nil)
                return FreshInstallReport(appName: name, bundleID: bundleID, path: target, version: Self.text([versions[0]]), folder: root, leftovers: left)
            }
            try Task.checkCancellation()
            let grant = try await path.rollbackAuthorizer.authorize(prompt: prompt)
            defer { grant.end() }
            try Task.checkCancellation()
            try HelperPolicy.requireAbsent(target)
            progress?(.installing)
            var problem: Error?
            do { try await helper.installCatalogueApp(bundleID, fromPackageAt: artifact.path, list: list, grant: grant.data) }
            catch { problem = error }
            // Judged from the disk: a reply can be lost after a good install.
            guard FileSafety.exists(target) else {
                throw problem ?? InstallRefusal.installerFailed("the package did not install \(target)")
            }
            let facts: BundleFacts
            do {
                facts = try BundleFacts.read(bundleAt: target)
                guard facts.bundleID == bundleID else {
                    throw InstallRefusal.signatureInvalid("\(target) has bundle ID \(facts.bundleID), expected \(bundleID)")
                }
                // Some packages label the app with another of its two version numbers, so either answer will do.
                guard versions.contains(where: { $0.short == facts.shortVersion && ($0.build == nil || $0.build == facts.build) })
                        || SourceVersioning.matchesOffer(offer, short: facts.shortVersion, build: facts.build) else {
                    throw InstallRefusal.versionMismatch("\(target) is \(InstallTarget.versionText(facts.shortVersion, facts.build)), the package holds \(Self.text(versions))")
                }
                try verifier.verifySignature(ofBundleAt: target, teamID: entry.teamID)
                try verifier.assessGatekeeper(ofBundleAt: target)
            } catch let refusal as InstallRefusal {
                throw InstallRefusal.unresolved("the app now at \(target) failed Patched's checks (\(refusal.message)). Don't open it. Delete it and install \(entry.name) from its developer")
            }
            let left = try engine.settle(&journal, then: nil)
            return FreshInstallReport(appName: name, bundleID: bundleID, path: target,
                                      version: InstallTarget.versionText(facts.shortVersion, facts.build), folder: root, leftovers: left)
        }
    }
}
