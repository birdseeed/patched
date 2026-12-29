import Foundation
import CryptoKit
import UpdateSources
import UpdateInstaller

// A new app from its developer's installer package (PackageFirstInstall.swift). Fakes and temporary folders only: the
// helper, macOS's password prompt, pkgutil and spctl are stand-ins, and "/Applications" is a folder in the sandbox.

private struct PackageWorld {
    let box: Sandbox
    let root: String
    let downloader = FakeDownloader()
    let helper = FakeHelper()
    let url = "https://example.test/Example.pkg"
    var target: String { root + "/Example.app" }

    let cask: Bool

    init(magic: [UInt8] = Array("xar!".utf8), cask: Bool = false) throws {
        self.cask = cask
        box = try Sandbox()
        root = box.root + "/Applications"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let package = box.fixtures + "/Example.pkg"
        try makeFlatPackage(at: package, magic: magic)
        downloader.serve(url, from: package)
        installs()
    }

    /// What the package leaves behind.
    func installs(id: String = bundleID, short: String = "2.0", team: String? = teamA, notarised: Bool = true) {
        let target = target
        helper.onCatalogueInstall = { try makeApp(at: target, id: id, short: short, build: "200", team: team, notarised: notarised) }
    }

    func install(packageApp: String? = "Example.app", packageID: String? = nil, offer o: UpdateOffer? = nil, distribution: String? = nil,
                 packages: any PackageVerifying = fixturePackageVerifier(), authorizer: FakeRollbackAuthorizer = FakeRollbackAuthorizer(),
                 pkg: Bool = true, policies: AppPolicies = .none, dryRun: Bool = false) async throws -> FreshInstallReport {
        let entry = SelfServiceEntry(name: "Example", teamID: teamA, bundleID: bundleID,
                                     source: cask ? .homebrewCask(token: "example") : .sparkle(feed: URL(string: "https://example.test/appcast.xml")!), packageApp: packageApp, packageID: packageID)
        let path = helperPath(helper, packages: packages, pkg: pkg, authorizer: authorizer,
                              distributions: fakeDistributions(distribution ?? distributionXML(id: bundleID, version: nil, bundle: "2.0")))
        return try await UpdateInstaller(locations: box.locations, downloader: downloader, verifier: FakeVerifier(), teamIDReader: fakeTeamReader,
                                         adminPath: path, selfServiceRoot: root, appPolicies: { policies })
            .installPackage(entry, offer: o ?? offer(url, format: .pkg), list: Self.list, prompt: "Install Example", root: root, dryRun: dryRun)
    }
    static let list = SignedInstallCatalogue(data: Data("list".utf8), signatureText: "signature")

    func expectClean(line: Int = #line) throws {
        let downloads = (try? FileManager.default.contentsOfDirectory(atPath: box.locations.downloads)) ?? []
        try expect(downloads.isEmpty, "downloads left: \(downloads)", line: line)
        try expect(JournalStore(directory: box.locations.transactions).unfinished().isEmpty, "unfinished journals left", line: line)
    }
}

func registerPackageFirstInstallChecks() {
    check("new app from a package: checked, approved once, installed by the helper, then checked again") {
        let w = try PackageWorld(), authorizer = FakeRollbackAuthorizer()
        let report = try await w.install(authorizer: authorizer)
        try expectEqual(report.path, w.target); try expectEqual(report.version, "2.0 (200)"); try expectEqual(report.bundleID, bundleID)
        try expectEqual(authorizer.prompts, ["Install Example"]); try expectEqual(authorizer.ended, 1, "the approval was kept")
        try expectEqual(w.helper.catalogueInstalls.count, 1)
        let call = w.helper.catalogueInstalls[0]
        try expect(call.bundleID == bundleID && call.list == PackageWorld.list && call.grant == FakeRollbackAuthorizer.grant && call.package.hasSuffix(".pkg"), "\(call)")
        try w.expectClean()
    }

    check("new app from a package: an address that doesn't say what it serves works too") {
        let w = try PackageWorld()
        w.downloader.serve("https://example.test/latest", from: w.box.fixtures + "/Example.pkg")
        _ = try await w.install(offer: offer("https://example.test/latest", format: .unknown))
        try expect(w.helper.catalogueInstalls[0].package.hasSuffix(".pkg"), w.helper.catalogueInstalls[0].package)
        try w.expectClean()
    }

    check("new app from a package: a version listed by its build is matched against the package's build, as for Microsoft's apps") {
        func xml(_ build: String) -> String {
            "<installer-gui-script><pkg-ref id=\"x\"><bundle-version><bundle id=\"\(bundleID)\" CFBundleShortVersionString=\"16.118.1\" CFBundleVersion=\"\(build)\"/></bundle-version></pkg-ref></installer-gui-script>"
        }
        let listed = UpdateOffer(displayVersion: "16.118.26121929", buildVersion: nil, downloadURL: URL(string: "https://example.test/Example.pkg")!,
                                 format: .pkg, source: .homebrewCask(token: "example"))
        let w = try PackageWorld(cask: true)
        let target = w.target
        w.helper.onCatalogueInstall = { try makeApp(at: target, id: bundleID, short: "16.118.1", build: "16.118.26121929", team: teamA, notarised: true) }
        try expectEqual(try await w.install(offer: listed, distribution: xml("16.118.26121929")).version, "16.118.1 (16.118.26121929)")
        let older = try PackageWorld(cask: true)
        try await expectRefusal("package_version_mismatch") { _ = try await older.install(offer: listed, distribution: xml("16.110.26010101")) }
        try expect(older.helper.catalogueInstalls.isEmpty, "installed an older build")
    }

    check("new app from a package: a package that names only itself is known by the identifier in the list, as for Zoom") {
        let xml = distributionXML(id: "us.zoom.pkg.videomeeting", version: "2.0")
        let w = try PackageWorld()
        try expectEqual(try await w.install(packageID: "us.zoom.pkg.videomeeting", distribution: xml).version, "2.0 (200)")
        for id in [nil, "us.zoom.pkg.other"] {
            let other = try PackageWorld()
            try await expectRefusal("package_version_mismatch") { _ = try await other.install(packageID: id, distribution: xml) }
            try expect(other.helper.catalogueInstalls.isEmpty, "installed")
        }
    }

    check("new app from a package: nothing is asked or installed unless every check on the package passes") {
        func refused(_ code: String, _ what: String, _ world: PackageWorld, _ body: (FakeRollbackAuthorizer) async throws -> Void) async throws {
            let authorizer = FakeRollbackAuthorizer()
            try await expectRefusal(code) { try await body(authorizer) }
            try expect(authorizer.prompts.isEmpty && world.helper.catalogueInstalls.isEmpty, "\(what): asked or installed")
            try expect(!FileSafety.exists(world.target), "\(what): installed")
            try world.expectClean()
        }
        let w = try PackageWorld()
        try await refused("package_signature_invalid", "another developer", w) {
            _ = try await w.install(packages: RefusingPackages(.packageSignatureInvalid("signed by BBBBBBBBBB")), authorizer: $0)
        }
        try await refused("package_version_mismatch", "a package for another app", w) {
            _ = try await w.install(distribution: distributionXML(id: "com.example.other", version: nil, bundle: "2.0"), authorizer: $0)
        }
        try await refused("package_version_mismatch", "an older version", w) {
            _ = try await w.install(distribution: distributionXML(id: bundleID, version: nil, bundle: "1.0"), authorizer: $0)
        }
        try await refused("unsupported_format", "a zip", w) { _ = try await w.install(offer: offer(w.url, format: .zip), authorizer: $0) }
        try await refused("unsupported_format", "an app listed without a package", w) { _ = try await w.install(packageApp: nil, authorizer: $0) }
        try await refused("unsupported_format", "a path instead of a name", w) { _ = try await w.install(packageApp: "../Example.app", authorizer: $0) }
        try await refused("admin_replace_unavailable", "packages switched off", w) { _ = try await w.install(authorizer: $0, pkg: false) }
        w.helper.active = false
        try await refused("admin_replace_unavailable", "the helper off", w) { _ = try await w.install(authorizer: $0) }
        let notPackage = try PackageWorld(magic: Array("PK\u{3}\u{4}".utf8))
        try await refused("package_malformed", "not a package", notPackage) { _ = try await notPackage.install(authorizer: $0) }
    }

    check("new app from a package: refused where something is already installed, before downloading") {
        let w = try PackageWorld()
        try makeApp(at: w.target, id: "com.example.other", short: "1.0", build: "1")
        try await expectRefusal("destination_exists") { _ = try await w.install() }
        try expectEqual(try BundleFacts.read(bundleAt: w.target).bundleID, "com.example.other")
        try expect(w.helper.catalogueInstalls.isEmpty, "called the helper"); try w.expectClean()
    }

    check("new app from a package: no password, no install") {
        let w = try PackageWorld()
        try await expectRefusal("admin_denied") { _ = try await w.install(authorizer: FakeRollbackAuthorizer(refusal: .adminDenied("cancelled"))) }
        try expect(w.helper.catalogueInstalls.isEmpty && !FileSafety.exists(w.target), "installed without approval"); try w.expectClean()
    }

    check("new app from a package: a helper that refuses, or a package that installs nothing, is a failure") {
        let w = try PackageWorld()
        w.helper.onCatalogueInstall = nil
        w.helper.failCatalogueInstall = .cannotPinIdentity("not in the install catalogue")
        try await expectRefusal("cannot_pin_identity") { _ = try await w.install() }
        w.helper.failCatalogueInstall = nil
        try await expectRefusal("installer_failed") { _ = try await w.install() }
        try w.expectClean()
        // The helper's answer was lost after a good install.
        w.installs(); w.helper.failCatalogueInstall = .installerFailed("no answer")
        try expectEqual(try await w.install().version, "2.0 (200)")
    }

    check("new app from a package: what it installed must be the listed app, by its developer, notarised, at the version it named") {
        let cases: [(String, (PackageWorld) -> Void)] = [
            ("another app", { $0.installs(id: "com.example.other") }), ("another developer", { $0.installs(team: teamB) }),
            ("not notarised", { $0.installs(notarised: false) }), ("another version", { $0.installs(short: "1.0") }),
        ]
        for (what, change) in cases {
            let w = try PackageWorld()
            change(w)
            do { _ = try await w.install(); throw CheckFailure(description: "\(what) was accepted") }
            catch let refusal as InstallRefusal { try expectEqual(refusal.code, "unresolved", what) }
            try w.expectClean()
        }
    }

    check("new app from a package: a dry run checks the package without the helper, a password or an install") {
        let w = try PackageWorld(), authorizer = FakeRollbackAuthorizer()
        w.helper.active = false
        try expectEqual(try await w.install(authorizer: authorizer, dryRun: true).version, "2.0")
        try expect(authorizer.prompts.isEmpty && w.helper.catalogueInstalls.isEmpty && !FileSafety.exists(w.target), "did more than check")
        try w.expectClean()
    }

    check("helper: the pins for a new app come only from a list signed by the release key, in date, that names its package") {
        let key = Curve25519.Signing.PrivateKey(), publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let now = ISO8601DateFormatter().date(from: "2026-12-25T12:00:00Z")!
        func signed(expires: String = "2027-06-30T00:00:00Z") throws -> SignedInstallCatalogue {
            func app(_ id: String, _ package: String?) -> [String: Any] {
                var app: [String: Any] = ["name": "Example", "bundleID": id, "teamID": teamA, "category": "Utilities",
                                          "description": ["en": "x"], "source": ["homebrewCask": "example"]]
                app["packageApp"] = package
                return app
            }
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "serial": 1, "expires": expires,
                                                                   "apps": [app("com.example.pkg", "Example App.app"), app("com.example.zip", nil)]] as [String: Any])
            return SignedInstallCatalogue(data: data, signatureText: try key.signature(for: InstallCatalogue.signingContext + data).base64EncodedString())
        }
        let list = try signed()
        let found = try HelperPolicy.catalogueApp("com.example.pkg", in: list, now: now, publicKeyBase64: publicKey)
        try expect(found.teamID == teamA && found.target == "/Applications/Example App.app" && found.packageID == "com.example.pkg", "\(found)")
        func refused(_ code: String, _ id: String, _ list: SignedInstallCatalogue, key: String) async throws {
            try await expectRefusal(code) { _ = try HelperPolicy.catalogueApp(id, in: list, now: now, publicKeyBase64: key) }
        }
        try await refused("unsupported_format", "com.example.zip", list, key: publicKey)
        try await refused("cannot_pin_identity", "com.example.other", list, key: publicKey)
        try await refused("cannot_pin_identity", "com.example.pkg", list, key: CuratedCatalogue.publicKeyBase64)
        try await refused("cannot_pin_identity", "com.example.pkg", SignedInstallCatalogue(data: list.data + Data(" ".utf8), signatureText: list.signatureText), key: publicKey)
        try await refused("cannot_pin_identity", "com.example.pkg", try signed(expires: "2026-12-25T11:00:00Z"), key: publicKey)
    }
}

/// Updating an app whose package names only itself (`HelperPolicy.checkUpdate`), as the helper decides it.
func registerPackageUpdateChecks() {
    let zoomID = "us.zoom.xos", packageID = "us.zoom.pkg.videomeeting", zoomPath = "/Applications/zoom.us.app"
    let key = Curve25519.Signing.PrivateKey(), publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let now = ISO8601DateFormatter().date(from: "2026-12-29T12:00:00Z")!
    func signed(_ changes: [String: Any?] = [:], expires: String = "2027-06-30T00:00:00Z", by signer: Curve25519.Signing.PrivateKey? = nil) throws -> SignedInstallCatalogue {
        var app: [String: Any] = ["name": "Zoom", "bundleID": zoomID, "teamID": teamA, "category": "Communication", "description": ["en": "x"],
                                  "source": ["homebrewCask": "zoom"], "packageApp": "zoom.us.app", "packageID": packageID]
        for (key, value) in changes { app[key] = value }
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "serial": 1, "expires": expires, "apps": [app]] as [String: Any])
        return SignedInstallCatalogue(data: data, signatureText: try (signer ?? key).signature(for: InstallCatalogue.signingContext + data).base64EncodedString())
    }
    func update(_ xml: String, list: SignedInstallCatalogue?, short: String? = "7.3.0 (93366)", build: String? = "7.3.0.93366",
                team: String = teamA, target: String = zoomPath, components: [String] = []) throws {
        let data = Data(xml.utf8)
        try HelperPolicy.checkUpdate(of: BundleFacts(bundleID: zoomID, shortVersion: short, build: build, sparklePublicEDKey: nil), teamID: team, at: target,
                                     distribution: try PackageDistribution.versions(in: data, bundleID: zoomID), components: components,
                                     packageRefs: { (try? PackageDistribution.versions(in: data, bundleID: $0).packageRefs) ?? [] },
                                     list: list, now: now, publicKeyBase64: publicKey)
    }
    func refused(_ what: String, _ body: () throws -> Void) throws {
        do { try body() } catch let refusal as InstallRefusal { try expectEqual(refusal.code, "package_version_mismatch", what); return }
        throw CheckFailure(description: "\(what) was accepted")
    }
    let newer = distributionXML(id: packageID, version: "7.3.1.94000")

    check("helper: a package that names only itself updates the app the signed list gives it to, as for Zoom") {
        try update(newer, list: try signed())
        try update(distributionXML(id: packageID, version: "7.3.0.93366"), list: try signed())
        try update(distributionXML(id: packageID, version: "7.3.0.94000"), list: try signed())
    }

    check("helper: a package that names only itself is refused without a list signed by the release key and in date") {
        let list = try signed()
        try refused("no list") { try update(newer, list: nil) }
        try refused("a list signed by someone else") { try update(newer, list: try signed(by: Curve25519.Signing.PrivateKey())) }
        try refused("a changed list") { try update(newer, list: SignedInstallCatalogue(data: list.data + Data(" ".utf8), signatureText: list.signatureText)) }
        try refused("an unsigned list") { try update(newer, list: SignedInstallCatalogue(data: list.data, signatureText: "")) }
        try refused("an expired list") { try update(newer, list: try signed(expires: "2026-12-29T11:00:00Z")) }
    }

    check("helper: the list must give the package to this very app: bundle ID, developer, place and identifier") {
        try refused("listed for another app") { try update(newer, list: try signed(["bundleID": "us.zoom.other"])) }
        try refused("listed for another developer") { try update(newer, list: try signed(["teamID": teamB])) }
        try refused("installed by another developer") { try update(newer, list: try signed(), team: teamB) }
        try refused("another place") { try update(newer, list: try signed(), target: "/Applications/Other/zoom.us.app") }
        try refused("another package identifier") { try update(newer, list: try signed(["packageID": "us.zoom.pkg.other"])) }
        try refused("listed without an identifier") { try update(newer, list: try signed(["packageID": nil as Any?])) }
        try refused("another app's package") { try update(distributionXML(id: "us.zoom.pkg.rooms", version: "9.0"), list: try signed()) }
        try refused("no version") { try update(distributionXML(id: packageID, version: nil), list: try signed()) }
    }

    check("helper: no downgrade through a package that names only itself, the build in brackets included") {
        for version in ["7.2.9.99999", "7.3.0.93365", "7.3.0"] {
            try refused(version) { try update(distributionXML(id: packageID, version: version), list: try signed()) }
        }
        try refused("an installed app with no version") { try update(newer, list: try signed(), short: nil, build: nil) }
        // An installed copy whose versions disagree, or aren't numbers, can't show that the package is no older.
        for (short, build) in [("7.3.0 (93366)", nil), ("7.3.0 (93366)", "7.3.0.1"), ("7.3.0 (beta)", "7.3.0.93366")] as [(String, String?)] {
            for version in ["7.3.0.1", "7.3.1.94000"] {
                try refused("\(version) over \(short), \(build ?? "no build")") {
                    try update(distributionXML(id: packageID, version: version), list: try signed(), short: short, build: build)
                }
            }
        }
        // Without brackets the build still counts where it continues the short version.
        try refused("an older build") { try update(distributionXML(id: packageID, version: "7.3.0.93365"), list: try signed(), short: "7.3.0") }
        try refused("a version that isn't numbers") { try update(distributionXML(id: packageID, version: "8.0-beta"), list: try signed()) }
    }

    check("helper: the service reads the package itself and takes the identifier from the list it is given") {
        let folder = NSTemporaryDirectory() + "uicheck-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        var number = 0
        func judge(_ xml: String, list: SignedInstallCatalogue?) throws {
            number += 1
            let work = folder + "/\(number)"
            try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
            try HelperService(distributions: FixedDistribution(data: Data(xml.utf8)))
                .checkVersions(of: work + "/update.pkg", updating: BundleFacts(bundleID: zoomID, shortVersion: "7.3.0 (93366)", build: "7.3.0.93366", sparklePublicEDKey: nil),
                               teamID: teamA, at: zoomPath, in: work, list: list, now: now, publicKeyBase64: publicKey)
        }
        try judge(newer, list: try signed())
        try judge(distributionXML(id: zoomID, version: nil, bundle: "7.4"), list: nil)
        try refused("no list") { try judge(newer, list: nil) }
        try refused("a list signed by someone else") { try judge(newer, list: try signed(by: Curve25519.Signing.PrivateKey())) }
        try refused("an older package") { try judge(distributionXML(id: packageID, version: "7.2.0.1"), list: try signed()) }
    }

    check("helper: a package that names the app is judged by that alone, whatever the list says") {
        let both = { (version: String) in distributionXML(id: zoomID, version: nil, bundle: version)
            .replacingOccurrences(of: "</installer-gui-script>", with: "<pkg-ref id=\"\(packageID)\" version=\"99.0\"/></installer-gui-script>") }
        try update(both("7.4"), list: nil)
        try refused("an older app beside a newer identifier") { try update(both("7.2"), list: try signed()) }
        try refused("an older app in a component") { try update(distributionXML(id: packageID, version: "99.0"), list: try signed(), components: ["7.2"]) }
    }
}

private struct FixedDistribution: PackageDistributionReading {
    let data: Data
    func distribution(ofPackageAt path: String, scratch: String) throws -> Data { data }
}

private struct RefusingPackages: PackageVerifying {
    let refusal: InstallRefusal
    init(_ refusal: InstallRefusal) { self.refusal = refusal }
    func verifyPackage(at path: String, teamID: String) throws { throw refusal }
}
