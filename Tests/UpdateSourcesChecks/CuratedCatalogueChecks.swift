import Foundation
import CryptoKit
@_spi(Testing) import UpdateSources

/// The curated catalogue: strict decoding, the signature and its context, expiry, the serial floor, the cache, the
/// checker's use of it, and the repository's own catalogue/catalogue.json.
func registerCuratedCatalogueChecks() {
    let repoRoot = fixtureRoot.deletingLastPathComponent().deletingLastPathComponent()
    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let now = ISO8601DateFormatter().date(from: "2026-12-07T12:00:00Z")!
    let env = HostEnvironment(arch: .arm64, osVersion: "15.1")

    func json(serial: Int = 2, expires: String = "2027-06-30T00:00:00Z", apps: String) -> Data {
        Data(#"{"version":1,"serial":\#(serial),"expires":"\#(expires)","apps":[\#(apps)]}"#.utf8)
    }
    func sign(_ data: Data, context: Bool = true) throws -> String {
        try key.signature(for: context ? CuratedCatalogue.signingContext + data : data).base64EncodedString() + "\n"
    }
    /// The work threw `CuratedCatalogue.Invalid` (and nothing else).
    func refusedAsInvalid(_ work: () throws -> CuratedCatalogue) -> Bool {
        if case .failure(let error) = Result(catching: work), error is CuratedCatalogue.Invalid { return true }
        return false
    }
    func rejects(_ apps: String, _ what: String) throws {
        try expect(refusedAsInvalid { try CuratedCatalogue.decode(json(apps: apps)) }, "accepted: \(what)")
    }
    let feedEntry = #"{"bundleID":"com.example.app","source":{"sparkle":"https://updates.example.test/appcast.xml"}}"#
    let caskEntry = #"{"bundleID":"com.example.other","note":"pinned","source":{"homebrewCask":"example"}}"#
    let noneEntry = #"{"bundleID":"com.example.helper","noSource":true}"#
    let routeEntry = #"{"bundleID":"com.example.big","vendorPackage":{"url":"https://dl.example.test/Big.pkg","maxBytes":1048576,"installPath":"/Applications/Big.app","teamID":"ABCDE12345"}}"#

    check("curated: decodes sources, noSource and vendor packages") {
        let c = try CuratedCatalogue.decode(json(apps: [feedEntry, caskEntry, noneEntry, routeEntry].joined(separator: ",")))
        try expectEqual(c.serial, 2)
        try expectEqual(c.feeds["com.example.app"], .sparkle(feed: URL(string: "https://updates.example.test/appcast.xml")!))
        try expectEqual(c.feeds["com.example.other"], .homebrewCask(token: "example"))
        try expectEqual(c.noSource, ["com.example.helper"])
        try expectEqual(c.vendorPackages["com.example.big"]?.teamID, "ABCDE12345")
        try expectEqual(c.vendorPackages["com.example.big"]?.installPath, "/Applications/Big.app")
    }
    check("curated: strict decoding refuses anything unexpected") {
        try rejects(#"{"bundleID":"com.example.app","source":{"sparkle":"http://x.test/a.xml"}}"#, "http feed")
        try rejects(#"{"bundleID":"com.example.app","source":{"sparkle":"https://x.test/a.xml","electron":"https://x.test/b"}}"#, "two sources")
        try rejects(#"{"bundleID":"com.example.app","source":{"appStore":"1"}}"#, "App Store source")
        try rejects(#"{"bundleID":"com.example.app","source":{"homebrewCask":"Bad Token"}}"#, "bad cask token")
        try rejects(#"{"bundleID":"com.example.app","extra":1,"noSource":true}"#, "unknown key")
        try rejects(#"{"bundleID":"com.example.app","noSource":true,"source":{"homebrewCask":"x"}}"#, "noSource with a source")
        try rejects(#"{"bundleID":"com.example.app","noSource":false}"#, "noSource false")
        try rejects(#"{"bundleID":"com.example.app"}"#, "empty entry")
        try rejects(#"{"bundleID":"not a bundle id","noSource":true}"#, "bad bundle ID")
        try rejects(noneEntry + "," + noneEntry, "duplicate")
        for route in [#""url":"https://x.test/a.pkg","maxBytes":1,"installPath":"/Users/Shared/A.app","teamID":"ABCDE12345""#,
                      #""url":"https://x.test/a.pkg","maxBytes":1,"installPath":"/Applications/../tmp/A.app","teamID":"ABCDE12345""#,
                      #""url":"https://x.test/a.pkg","maxBytes":1,"installPath":"/Applications/A.app","teamID":"abc""#,
                      #""url":"https://x.test/a.pkg","maxBytes":0,"installPath":"/Applications/A.app","teamID":"ABCDE12345""#,
                      #""url":"https://x.test/a.pkg","maxBytes":4294967296,"installPath":"/Applications/A.app","teamID":"ABCDE12345""#,
                      #""url":"http://x.test/a.pkg","maxBytes":1,"installPath":"/Applications/A.app","teamID":"ABCDE12345""#] {
            try rejects(#"{"bundleID":"com.example.app","vendorPackage":{\#(route)}}"#, "route \(route)")
        }
        for top in [#"{"version":2,"serial":1,"expires":"2027-01-01T00:00:00Z","apps":[]}"#,
                    #"{"version":1,"serial":0,"expires":"2027-01-01T00:00:00Z","apps":[]}"#,
                    #"{"version":1,"serial":1,"apps":[]}"#,
                    #"{"version":1,"serial":1,"expires":"soon","apps":[]}"#,
                    #"{"version":1,"serial":1,"expires":"2027-01-01T00:00:00Z","apps":[],"more":true}"#] {
            try expect(refusedAsInvalid { try CuratedCatalogue.decode(Data(top.utf8)) }, "accepted top level \(top)")
        }
    }
    check("curated: the signature covers the context and the exact bytes; expired catalogues are refused") {
        let data = json(apps: feedEntry)
        _ = try CuratedCatalogue.verified(data, signatureText: try sign(data), now: now, publicKeyBase64: publicKey)
        try expect(!CuratedCatalogue.verifySignature(data, signatureText: try sign(data, context: false), publicKeyBase64: publicKey),
                   "a signature without the catalogue context (a release-style signature) verified")
        var tampered = data; tampered[tampered.count - 3] ^= 0x01
        try expect(!CuratedCatalogue.verifySignature(tampered, signatureText: try sign(data), publicKeyBase64: publicKey), "tampered bytes verified")
        try expect(!CuratedCatalogue.verifySignature(data, signatureText: try sign(data)), "verified against the real key with a test key's signature")
        let old = json(expires: "2026-12-01T00:00:00Z", apps: feedEntry)
        let oldSignature = try sign(old)
        try expect(refusedAsInvalid { try CuratedCatalogue.verified(old, signatureText: oldSignature, now: now, publicKeyBase64: publicKey) },
                   "expired catalogue accepted")
    }

    func provider(_ fetcher: FakeFetcher, _ dir: URL, at time: Date = now) -> CuratedCatalogueProvider {
        CuratedCatalogueProvider(fetcher: fetcher, cacheDirectory: dir, publicKeyBase64: publicKey, now: { time })
    }
    func serving(_ data: Data, _ signature: String) -> FakeFetcher {
        FakeFetcher([CuratedCatalogue.url.absoluteString: .success(data), CuratedCatalogue.signatureURL.absoluteString: .success(Data(signature.utf8))])
    }
    func tempDir() -> URL { testTemporaryDirectory.appendingPathComponent("curated-\(UUID().uuidString)") }
    /// The cache's age is read from the files' modification dates: pin them to the fake clock.
    func setCacheTime(_ dir: URL, _ time: Date) throws {
        for name in ["curated-catalogue.json", "curated-catalogue.json.sig"] {
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: dir.appendingPathComponent(name).path)
        }
    }

    check("curated provider: a verified download is used and cached; the fresh cache needs no request") {
        defer { CuratedCatalogue.activate(.baseline) }
        let dir = tempDir(), data = json(apps: routeEntry)
        let first = await provider(serving(data, try sign(data)), dir).catalogue()
        try expectEqual(first.serial, 2)
        try expectEqual(VendorPackages.route(forBundleID: "com.example.big")?.teamID, "ABCDE12345", "the active catalogue feeds VendorPackages")
        try setCacheTime(dir, now)
        let offline = FakeFetcher()
        let second = await provider(offline, dir).catalogue()
        try expectEqual(second, first); try expectEqual(offline.requests, [], "a fresh cache was fetched again")
    }
    check("curated provider: bad signatures, failures and older serials fall back") {
        let dir = tempDir(), good = json(serial: 5, apps: feedEntry)
        _ = await provider(serving(good, try sign(good)), dir).catalogue()
        try setCacheTime(dir, now)
        let later = now.addingTimeInterval(CuratedCatalogueProvider.ttl + 60)
        // An older but validly signed catalogue (a replay) is refused: the cached serial 5 stays.
        let older = json(serial: 4, apps: noneEntry)
        let replay = serving(older, try sign(older))
        try expectEqual(await provider(replay, dir, at: later).catalogue().serial, 5)
        try expect(replay.requests.contains(CuratedCatalogue.url.absoluteString), "a stale cache must try the network")
        // A bad signature is refused.
        let forged = json(serial: 9, apps: noneEntry)
        try expectEqual(await provider(serving(forged, try sign(good)), dir, at: later).catalogue().serial, 5)
        // Offline: the cached copy, re-verified.
        try expectEqual(await provider(FakeFetcher(), dir, at: later).catalogue().serial, 5)
        // A cache file changed on disk is not trusted: the baseline is used.
        try Data(json(serial: 7, apps: noneEntry)).write(to: dir.appendingPathComponent("curated-catalogue.json"))
        try expectEqual(await provider(FakeFetcher(), dir, at: later).catalogue(), .baseline)
        CuratedCatalogue.activate(.baseline)
    }
    check("curated provider: nothing cached and nothing downloaded means the baseline") {
        try expectEqual(await provider(FakeFetcher(), tempDir()).catalogue(), .baseline)
        CuratedCatalogue.activate(.baseline)
    }

    struct Fixed: CuratedCatalogueProviding { let value: CuratedCatalogue; func catalogue() async -> CuratedCatalogue { value } }
    check("checker: curated noSource and sources apply; the user's catalogue still wins") {
        let curated = CuratedCatalogue(serial: 3, expires: nil, feeds: ["com.example.app": .sparkle(feed: URL(string: sparkleFeedURL)!)],
                                       noSource: ["com.example.helper"])
        let fetcher = FakeFetcher([sparkleFeedURL: .success(try fixture("appcast-realistic.xml"))])
        let dir = testTemporaryDirectory.appendingPathComponent("curated-chk-\(UUID().uuidString)")
        func checker(_ user: UserCatalogue = .empty) -> UpdateChecker {
            UpdateChecker(fetcher: fetcher, caskIndex: CaskIndexProvider(fetcher: FakeFetcher(), cacheDirectory: dir), catalogue: user,
                          environment: env, teamID: { _ in "TEAM123456" }, storeCountry: "gb", curated: Fixed(value: curated))
        }
        let helper = InstalledApp(name: "Helper", path: "/Applications/Helper.app", bundleID: "com.example.helper", shortVersion: "1.0", build: "1")
        let main = InstalledApp(name: "Example", path: "/Applications/Example.app", bundleID: "com.example.app", shortVersion: "1.0", build: "100")
        let out = await checker().check([helper, main])
        try expectEqual(out[0].noSourceReason, .updatedElsewhere)
        try expectEqual(out[1].source, .sparkle(feed: URL(string: sparkleFeedURL)!))
        let (_, lines) = await checker().explain(helper)
        try expect(lines.contains { $0.contains("no update of its own") }, "explain: \(lines)")
        // A user entry for the helper overrides the curated noSource.
        let user = UserCatalogue(entries: ["com.example.helper": .source(.sparkle(feed: URL(string: sparkleFeedURL)!))])
        try expectEqual(await checker(user).checkOne(helper).source, .sparkle(feed: URL(string: sparkleFeedURL)!))
    }

    check("repository catalogue: decodes, keeps every baseline entry, and its signature (when present) verifies") {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("catalogue/catalogue.json"))
        let c = try CuratedCatalogue.decode(data)
        for (id, source) in BuiltInCatalogue.feeds { try expectEqual(c.feeds[id], source, "baseline feed \(id) missing or changed") }
        for (id, route) in VendorPackages.baselineRoutes { try expectEqual(c.vendorPackages[id], route, "baseline package \(id) missing or changed") }
        try expect(c.expires.map { $0 > Date() } ?? false, "catalogue/catalogue.json has expired: move \"expires\" on and re-sign")
        let sigURL = repoRoot.appendingPathComponent("catalogue/catalogue.json.sig")
        if FileManager.default.fileExists(atPath: sigURL.path) {
            let text = try String(contentsOf: sigURL, encoding: .utf8)
            try expect(CuratedCatalogue.verifySignature(data, signatureText: text),
                       "catalogue.json.sig does not match catalogue.json: run ./scripts/sign-catalogue.sh")
        }
    }
}
