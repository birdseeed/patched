import Foundation
import Darwin
import UpdateSources
import UpdateInstaller
import ServiceManagement

// The privileged helper (PrivilegedHelper.swift, HelperService.swift). The XPC connection and the root daemon need a
// signed build and an approved helper, so they are checked on a real Mac by hand (scripts/admin-helper-runbook.md).
// Here: the helper's path and version rules, its reply format, and how the installer routes through a fake helper.

/// Stands in for the daemon: copies (never moves) the staged bundle over the target, as the real helper installs its
/// own copy, and records every call.
final class FakeHelper: PrivilegedHelperServing, @unchecked Sendable {
    let lock = NSLock()
    var active = true
    var failReplace: InstallRefusal?
    var failPackage: InstallRefusal?
    /// What the "package" leaves at the target.
    var onPackage: (@Sendable (String, String) throws -> Void)?
    private(set) var replacements: [(target: String, staged: String)] = []
    private(set) var packages: [(package: String, target: String)] = []

    var failStoreMove: InstallRefusal?
    /// What moving an app from the App Store does to the new copy.
    var onStoreMove: (@Sendable (String) throws -> Void)?
    private(set) var storeMoves: [String] = []
    private(set) var storeRestores: [String] = []

    var isActive: Bool { lock.withLock { active } }

    func replaceAppStoreApplication(at target: String, withStagedBundleAt staged: String) async throws {
        let (failure, hook) = lock.withLock { () -> (InstallRefusal?, (@Sendable (String) throws -> Void)?) in
            storeMoves.append(target); return (failStoreMove, onStoreMove)
        }
        if let failure { throw failure }
        try FileManager.default.removeItem(atPath: target)
        try FileManager.default.copyItem(atPath: staged, toPath: target)
        try hook?(target)
    }

    func restoreAppStoreApplication(at target: String, toBundleAt staged: String) async throws {
        lock.withLock { storeRestores.append(target) }
        try FileManager.default.removeItem(atPath: target)
        try FileManager.default.copyItem(atPath: staged, toPath: target)
    }

    func replaceApplication(at target: String, withStagedBundleAt staged: String) async throws {
        let failure = lock.withLock { () -> InstallRefusal? in replacements.append((target, staged)); return failReplace }
        if let failure { throw failure }
        let fm = FileManager.default
        try fm.removeItem(atPath: target)
        try fm.copyItem(atPath: staged, toPath: target)
    }

    func installPackage(at package: String, forApplicationAt target: String) async throws {
        let (failure, hook) = lock.withLock { () -> (InstallRefusal?, (@Sendable (String, String) throws -> Void)?) in
            packages.append((package, target)); return (failPackage, onPackage)
        }
        if let failure { throw failure }
        try hook?(package, target)
    }
}

func helperPath(_ helper: FakeHelper, replacer: FakeReplacer = FakeReplacer(), opener: FakeOpener = FakeOpener(),
                session: FakeSession = FakeSession(problem: "nobody at the screen"), prompt: Bool = false, pkg: Bool = true) -> AdminUpdatePath {
    AdminUpdatePath(replacer: replacer, packages: fixturePackageVerifier(), opener: opener,
                    waiter: VersionPollingWaiter(timeout: 1.5, interval: 0.02, stableReads: 2, settleInterval: 0.05, settleTimeout: 1.5),
                    session: session, allowsReplacement: prompt, allowsPackages: pkg, helper: helper)
}

func registerHelperChecks() {
    check("helper status: a never-registered daemon (.notFound) with its plist in the bundle is registered, not unavailable") {
        typealias R = SystemPrivilegedHelperRegistration
        try expectEqual(R.status(.notFound, plistInBundle: true), .notRegistered)
        try expectEqual(R.status(.notFound, plistInBundle: false), .unavailable)
        try expectEqual(R.status(.notRegistered, plistInBundle: true), .notRegistered)
        try expectEqual(R.status(.requiresApproval, plistInBundle: true), .requiresApproval)
        try expectEqual(R.status(.enabled, plistInBundle: true), .enabled)
    }
    check("helper policy: only an app directly in /Applications or one folder down, written plainly") {
        for good in ["/Applications/Google Drive.app", "/Applications/Utilities/Thing.app", "/Applications/A.app"] {
            try HelperPolicy.checkTarget(good)
        }
        for bad in ["/Applications", "/Applications/", "Applications/X.app", "/Applications/X", "/Applications//X.app",
                    "/Applications/./X.app", "/Applications/../X.app", "/Applications/.Hidden.app", "/Applications/a/b/X.app",
                    "/Users/me/Applications/X.app", "/System/Applications/Safari.app", "/Applications/X.app/", "/Applications/Outer.app/Inner.app",
                    "/Applications/.app", "/Applications/X.app\n"] {
            do { try HelperPolicy.checkTarget(bad); throw CheckFailure(description: "accepted \(bad)") }
            catch let refusal as InstallRefusal { try expectEqual(refusal.code, "unsafe_path", bad) }
        }
    }

    check("helper policy: staged bundles and packages come from a user's folder, never a system one") {
        try HelperPolicy.checkSource("/Users/me/Library/Application Support/Patched/updater/downloads/.mac-updater-1/X.app", suffix: ".app")
        try HelperPolicy.checkSource("/Users/me/Library/Application Support/Patched/updater/downloads/1/artifact.pkg", suffix: ".pkg")
        for bad in ["/Applications/X.app", "/System/X.app", "/Library/X.app", "/private/tmp/X.app", "/tmp/../Applications/X.app",
                    "relative/X.app", "/Users/me/X.zip", "/Users/me/./X.app"] {
            do { try HelperPolicy.checkSource(bad, suffix: ".app"); throw CheckFailure(description: "accepted \(bad)") }
            catch let refusal as InstallRefusal { try expectEqual(refusal.code, "unsafe_path", bad) }
        }
    }

    check("helper policy: strictly newer only; a package never older than the installed app") {
        try expect(HelperPolicy.isUpgrade(newShort: "135.0.1", newBuild: nil, oldShort: "134.0", oldBuild: "134.0.1"), "newer short")
        try expect(HelperPolicy.isUpgrade(newShort: "2.0", newBuild: "201", oldShort: "2.0", oldBuild: "200"), "newer build")
        try expect(!HelperPolicy.isUpgrade(newShort: "2.0", newBuild: "200", oldShort: "2.0", oldBuild: "200"), "same version")
        try expect(!HelperPolicy.isUpgrade(newShort: "1.9", newBuild: "999", oldShort: "2.0", oldBuild: "200"), "older short, newer build")
        try expect(!HelperPolicy.isUpgrade(newShort: nil, newBuild: nil, oldShort: "1.0", oldBuild: nil), "no version")
        try expect(HelperPolicy.isDowngrade(packageVersion: "133.0", installedShort: "134.0"), "older package")
        try expect(!HelperPolicy.isDowngrade(packageVersion: "134.0", installedShort: "134.0"), "same package")
        try expect(!HelperPolicy.isDowngrade(packageVersion: "135.0.1", installedShort: "134.0"), "newer package")
    }

    check("helper downgrade check: the app's own version wins over a fixed package label; the label is used only without one") {
        // UniFi Endpoint 4.4.1: <pkg-ref version="1.0">, PackageInfo <bundle CFBundleShortVersionString="4.4.1">.
        let unifi = PackageDistribution.Versions(packageRefs: ["1.0"])
        let found = HelperPolicy.versionsToCheck(distribution: unifi, components: ["4.4.1"])
        try expectEqual(found, ["4.4.1"])
        try expect(!found.contains { HelperPolicy.isDowngrade(packageVersion: $0, installedShort: "4.3.1") }, "4.4.1 refused over 4.3.1")
        // An older app inside a package with a high label is still a downgrade.
        let high = PackageDistribution.Versions(packageRefs: ["99.0"])
        try expect(HelperPolicy.versionsToCheck(distribution: high, components: ["4.3.0"])
            .contains { HelperPolicy.isDowngrade(packageVersion: $0, installedShort: "4.3.1") }, "older app accepted")
        // Distribution <bundle> versions count as the app's own too.
        let withBundle = PackageDistribution.Versions(packageRefs: ["1.0"], bundles: ["135.0.1"])
        try expectEqual(HelperPolicy.versionsToCheck(distribution: withBundle, components: []), ["135.0.1"])
        // No app version anywhere: the package label is all there is, and a low one is still refused.
        let labelOnly = HelperPolicy.versionsToCheck(distribution: unifi, components: [])
        try expectEqual(labelOnly, ["1.0"])
        try expect(labelOnly.contains { HelperPolicy.isDowngrade(packageVersion: $0, installedShort: "4.3.1") }, "label-only 1.0 accepted")
        try expectEqual(HelperPolicy.versionsToCheck(distribution: PackageDistribution.Versions(), components: []), [])
    }

    check("helper replies carry the refusal code, which the client turns back into the same refusal") {
        let reply = HelperPolicy.reply(InstallRefusal.notNewer("2.0 is not newer"))
        try expect(reply.hasPrefix("not_newer\t"), reply)
        try expectEqual(HelperPolicy.refusal(fromReply: reply) { .privilegedReplaceFailed($0) }.code, "not_newer")
        try expectEqual(HelperPolicy.refusal(fromReply: "something_new\tx") { .privilegedReplaceFailed($0) }.code, "privileged_replace_failed")
        try expectEqual(HelperPolicy.refusal(fromReply: "garbage") { .installerFailed($0) }.code, "installer_failed")
    }

    check("helper requirements: Developer ID from one team, Patched's own identifiers, nothing injectable") {
        let client = try PrivilegedHelperIdentity.clientRequirement(team: "Y9352JY7U8")
        try expect(client.contains("identifier \"im.patched.app\"") && client.contains("identifier \"im.patched.cli\"")
                   && client.contains("leaf[subject.OU] = \"Y9352JY7U8\"") && client.contains("1.2.840.113635.100.6.1.13"), client)
        let helper = try PrivilegedHelperIdentity.helperRequirement(team: "Y9352JY7U8")
        try expect(helper.contains("identifier \"im.patched.helper\"") && !helper.contains("im.patched.app"), helper)
        for bad in ["", "y9352jy7u8", "Y9352JY7U8\" or anchor apple", "TOOLONGTEAM1"] {
            do { _ = try PrivilegedHelperIdentity.clientRequirement(team: bad); throw CheckFailure(description: "accepted team \(bad)") }
            catch is InstallRefusal {}
        }
    }

    check("helper preference: on unless the user turned it off; the organisation's value wins and locks it") {
        let defaults = UserDefaults(suiteName: "helper-pref-\(UUID().uuidString)")!
        let none = ManagedPreferences(reader: HelperManagedFake([:]))
        try expectEqual(PrivilegedHelperPreference.read(managed: none, defaults: defaults), PrivilegedHelperPreference(wanted: true, locked: false))
        defaults.set(false, forKey: PrivilegedHelperPreference.userKey)
        try expectEqual(PrivilegedHelperPreference.read(managed: none, defaults: defaults), PrivilegedHelperPreference(wanted: false, locked: false))
        let forcedOn = ManagedPreferences(reader: HelperManagedFake([PrivilegedHelperPreference.managedKey: true]))
        try expectEqual(PrivilegedHelperPreference.read(managed: forcedOn, defaults: defaults), PrivilegedHelperPreference(wanted: true, locked: true))
        let forcedOff = ManagedPreferences(reader: HelperManagedFake([PrivilegedHelperPreference.managedKey: false]))
        defaults.set(true, forKey: PrivilegedHelperPreference.userKey)
        try expectEqual(PrivilegedHelperPreference.read(managed: forcedOff, defaults: defaults), PrivilegedHelperPreference(wanted: false, locked: true))
        // A managed value of the wrong type is ignored.
        let invalid = ManagedPreferences(reader: HelperManagedFake([PrivilegedHelperPreference.managedKey: "no"]))
        try expectEqual(PrivilegedHelperPreference.read(managed: invalid, defaults: defaults), PrivilegedHelperPreference(wanted: true, locked: false))
    }

    check("helper on: a root-owned app updates with no consent token and nobody at the screen, through the helper only") {
        let w = try world()
        let helper = FakeHelper(), replacer = FakeReplacer()
        let report = try await adminInstaller(w.box, admin: helperPath(helper, replacer: replacer), downloader: w.downloader)
            .update(appAt: w.target, offer: offer(v2zip), installable: true)
        try expectEqual(report.status, .installed)
        try expect(report.privileged, "\(report)")
        try expectEqual(helper.replacements.count, 1, "helper calls")
        try expectEqual(replacer.authorizations, 0, "macOS's prompt was used")
        try expect(helper.replacements[0].staged.hasPrefix(w.box.locations.downloads + "/.mac-updater-"), helper.replacements[0].staged)
        try expectConsistent(w, new: true)
        try expectClean(w.box)
    }

    check("helper off: the same update refuses needs_admin as before, and nothing reaches the helper") {
        let w = try world()
        let helper = FakeHelper()
        helper.active = false
        try await expectRefusal("needs_admin") {
            _ = try await adminInstaller(w.box, admin: helperPath(helper), downloader: w.downloader)
                .update(appAt: w.target, offer: offer(v2zip), installable: true)
        }
        try expect(helper.replacements.isEmpty && helper.packages.isEmpty, "helper used while off")
        try expectConsistent(w, new: false)
    }

    check("helper on: a helper refusal before anything changed leaves the app and no backup behind") {
        let w = try world()
        let helper = FakeHelper()
        helper.failReplace = .notarisationRejected("the admin helper refused: not notarised")
        try await expectRefusal("notarisation_rejected") {
            _ = try await adminInstaller(w.box, admin: helperPath(helper), downloader: w.downloader)
                .update(appAt: w.target, offer: offer(v2zip), installable: true)
        }
        try expectConsistent(w, new: false)
        try expect(backupsFolder(w.box).isEmpty, "backup kept: \(backupsFolder(w.box))")
    }

    check("helper on: a package installs through the helper, with no Installer window and no prompt") {
        let w = try packageWorld()
        let helper = FakeHelper(), opener = FakeOpener()
        let target = w.target
        helper.onPackage = { pkg, app in
            guard app == target, FileSafety.mode(pkg) == 0o400 else { throw CheckFailure(description: "bad call \(pkg) \(app)") }
            try installByInstaller(target)
        }
        let report = try await adminInstaller(w.box, admin: helperPath(helper, opener: opener), downloader: w.downloader, uid: geteuid())
            .update(appAt: w.target, offer: offer(v2pkg, format: .pkg, sha256: try sha256Hex(w.archive)), installable: true)
        try expectEqual(report.status, .installed)
        try expect(report.note?.contains("admin helper") == true, "\(String(describing: report.note))")
        try expectEqual(opener.opened.count, 0, "Installer opened")
        try expectEqual(helper.packages.count, 1)
        try expectConsistent(w, new: true)
    }

    check("helper on: a package the helper refuses with the app untouched is that refusal, and nothing is kept") {
        let w = try packageWorld()
        let helper = FakeHelper()
        helper.failPackage = .packageSignatureInvalid("the admin helper refused: wrong team")
        try await expectRefusal("package_signature_invalid") {
            _ = try await adminInstaller(w.box, admin: helperPath(helper), downloader: w.downloader, uid: geteuid())
                .update(appAt: w.target, offer: offer(v2pkg, format: .pkg, sha256: try sha256Hex(w.archive)), installable: true)
        }
        try expectConsistent(w, new: false)
        try expect(backupsFolder(w.box).isEmpty, "backup kept")
    }

    check("helper on: rolling back a root-owned app is never the helper's job") {
        let w = try world()
        let helper = FakeHelper()
        _ = try await adminInstaller(w.box, admin: helperPath(helper), downloader: w.downloader)
            .update(appAt: w.target, offer: offer(v2zip), installable: true)
        try await expectRefusal("needs_admin") {
            _ = try await adminInstaller(w.box, admin: helperPath(helper)).rollback(appAt: w.target, admin: AdminInteraction())
        }
        try expectEqual(helper.replacements.count, 1, "rollback reached the helper")
        try expectEqual(try version(w.target), "2.0")
    }

    check("package inside a disk image: the named package is taken out and installed; anything else there is ignored") {
        let w = try packageWorld()
        let folder = w.box.fixtures + "/image"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: w.archive, toPath: folder + "/Example.pkg")
        try Data("not a package".utf8).write(to: URL(fileURLWithPath: folder + "/Other.pkg"))
        let image = w.box.fixtures + "/v2.dmg"
        try dmg(from: folder, to: image)
        w.downloader.serve("https://example.test/v2.dmg", from: image)
        let helper = FakeHelper()
        let target = w.target, expected = try sha256Hex(w.archive)
        helper.onPackage = { pkg, _ in
            guard (try? PackageFile.sha256Hex(pkg)) == expected else { throw CheckFailure(description: "not the named package") }
            try installByInstaller(target)
        }
        let source = UpdateOffer(displayVersion: "2.0", buildVersion: "200", downloadURL: URL(string: "https://example.test/v2.dmg")!,
                                 sha256: try sha256Hex(image), format: .dmg, source: .homebrewCask(token: "example"),
                                 packageInDiskImage: "Example.pkg")
        try expect(source.installsPackage, "not a package offer")
        let report = try await adminInstaller(w.box, admin: helperPath(helper), downloader: w.downloader, uid: geteuid())
            .update(appAt: w.target, offer: source, installable: true)
        try expectEqual(report.status, .installed)
        try expectEqual(helper.packages.count, 1)
        try expectConsistent(w, new: true)
        try expectClean(w.box)
    }

    check("package inside a disk image: names with folders or no .pkg are never used; only disk images carry one") {
        let url = URL(string: "https://example.test/x.dmg")!
        for bad in ["../x.pkg", "a/b.pkg", ".x.pkg", "x.dmg", ""] {
            let o = UpdateOffer(displayVersion: "1", downloadURL: url, format: .dmg, source: .homebrewCask(token: "x"), packageInDiskImage: bad)
            try expect(o.packageInDiskImage == nil && !o.installsPackage, "accepted \(bad)")
        }
        let zip = UpdateOffer(displayVersion: "1", downloadURL: url, format: .zip, source: .homebrewCask(token: "x"), packageInDiskImage: "x.pkg")
        try expect(zip.packageInDiskImage == nil, "zip carried a package name")
    }

    check("package component versions: PackageInfo bundle entries for the app, top level and per component, nothing else") {
        let root = NSTemporaryDirectory() + "pkginfo-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/drive.pkg", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/other.pkg", withIntermediateDirectories: true)
        try Data(#"<pkg-info identifier="com.google.drivefs.arm64" version="135.0.1"><bundle id="com.google.drivefs" CFBundleShortVersionString="135.0.1" path="./Google Drive.app"><bundle id="com.google.drivefs.helper" CFBundleShortVersionString="9"/></bundle></pkg-info>"#.utf8)
            .write(to: URL(fileURLWithPath: root + "/drive.pkg/PackageInfo"))
        try Data(#"<pkg-info><bundle id="com.example.other" CFBundleShortVersionString="1.0"/></pkg-info>"#.utf8)
            .write(to: URL(fileURLWithPath: root + "/other.pkg/PackageInfo"))
        try expectEqual(PackageDistribution.componentVersions(expandedAt: root, bundleID: "com.google.drivefs"), ["135.0.1"])
        try expectEqual(PackageDistribution.componentVersions(expandedAt: root, bundleID: "com.example.missing"), [])
        // A link in place of a PackageInfo is never read.
        try fm.createDirectory(atPath: root + "/link.pkg", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: root + "/link.pkg/PackageInfo", withDestinationPath: root + "/drive.pkg/PackageInfo")
        try expectEqual(PackageDistribution.componentVersions(expandedAt: root, bundleID: "com.google.drivefs"), ["135.0.1"])
    }

    check("safe file copy: a symlink, a folder, someone else's file or an existing destination is refused") {
        let root = NSTemporaryDirectory() + "safe-copy-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/dir", withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: URL(fileURLWithPath: root + "/file"))
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/file")
        try SafeFileCopy.copyRegularFile(root + "/file", to: root + "/copy", maxBytes: 100, expectOwner: geteuid())
        try expectEqual(try String(contentsOfFile: root + "/copy", encoding: .utf8), "payload")
        try expectEqual(FileSafety.mode(root + "/copy"), 0o600)
        for (source, destination, owner, max) in [(root + "/link", root + "/c1", geteuid(), Int64(100)), (root + "/dir", root + "/c2", geteuid(), 100),
                                                  (root + "/file", root + "/c3", geteuid() &+ 1, 100), (root + "/file", root + "/copy", geteuid(), 100),
                                                  (root + "/file", root + "/c4", geteuid(), 3)] {
            do { try SafeFileCopy.copyRegularFile(source, to: destination, maxBytes: max, expectOwner: owner); throw CheckFailure(description: "copied \(source)") }
            catch is InstallRefusal {}
        }
        try expect(!FileSafety.exists(root + "/c1") && !FileSafety.exists(root + "/c4"), "partial copy left")
    }
    check("bundle digest: any change to a file, name, link or run permission changes it; owners' other bits and dates don't") {
        let root = NSTemporaryDirectory() + "digest-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        func make(_ name: String) throws -> String {
            let app = root + "/" + name
            try fm.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
            try fm.createDirectory(atPath: app + "/Contents/Empty", withIntermediateDirectories: true)
            try Data("tool".utf8).write(to: URL(fileURLWithPath: app + "/Contents/MacOS/Tool"))
            chmod(app + "/Contents/MacOS/Tool", 0o755)
            try Data("info".utf8).write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
            try fm.createSymbolicLink(atPath: app + "/Contents/Link", withDestinationPath: "MacOS/Tool")
            return app
        }
        let first = try make("a"), reference = try BundleDigest.sha256Hex(ofTreeAt: first)
        try expectEqual(reference.count, 64)
        let same = try make("b")
        chmod(same + "/Contents/Info.plist", 0o600)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: same + "/Contents/Info.plist")
        try expectEqual(try BundleDigest.sha256Hex(ofTreeAt: same), reference, "a copy differs")
        let changes: [(String, (String) throws -> Void)] = [
            ("contents", { try Data("Tool".utf8).write(to: URL(fileURLWithPath: $0 + "/Contents/Info.plist")) }),
            ("name", { try fm.moveItem(atPath: $0 + "/Contents/Info.plist", toPath: $0 + "/Contents/info2.plist") }),
            ("extra file", { try Data().write(to: URL(fileURLWithPath: $0 + "/Contents/New")) }),
            ("missing folder", { try fm.removeItem(atPath: $0 + "/Contents/Empty") }),
            ("not runnable", { chmod($0 + "/Contents/MacOS/Tool", 0o644) }),
            ("link", { try fm.removeItem(atPath: $0 + "/Contents/Link"); try fm.createSymbolicLink(atPath: $0 + "/Contents/Link", withDestinationPath: "Info.plist") }),
        ]
        for (index, change) in changes.enumerated() {
            let app = try make("c\(index)")
            try change.1(app)
            try expect(try BundleDigest.sha256Hex(ofTreeAt: app) != reference, "\(change.0) not noticed")
        }
        // Something that is neither a file, a folder nor a link, or can't be read, is never skipped.
        let odd = try make("odd")
        guard mkfifo(odd + "/Contents/Pipe", 0o600) == 0 else { throw CheckFailure(description: "mkfifo") }
        do { _ = try BundleDigest.sha256Hex(ofTreeAt: odd); throw CheckFailure(description: "digested a pipe") } catch is InstallRefusal {}
        if geteuid() != 0 {
            let locked = try make("locked")
            chmod(locked + "/Contents/Empty", 0)
            defer { chmod(locked + "/Contents/Empty", 0o700) }
            do { _ = try BundleDigest.sha256Hex(ofTreeAt: locked); throw CheckFailure(description: "skipped an unreadable folder") } catch is InstallRefusal {}
        }
    }
}

/// Managed preferences from a dictionary, for the helper preference check.
struct HelperManagedFake: ManagedPreferenceReading {
    let values: [String: Any]
    init(_ values: [String: Any]) { self.values = values }
    func isForced(_ key: String) -> Bool { values[key] != nil }
    func forcedValue(forKey key: String) -> Any? { values[key] }
}
