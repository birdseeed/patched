import Foundation
import CryptoKit
@_spi(Testing) import UpdateSources

/// The signed security fix list (strict decoding, signature and context, expiry, serial floor, cache, matching) and
/// Sparkle's `criticalUpdate`, the two signals that let an update skip the wait.
func registerSecurityFixChecks() {
    let repoRoot = fixtureRoot.deletingLastPathComponent().deletingLastPathComponent()
    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let now = ISO8601DateFormatter().date(from: "2026-12-11T12:00:00Z")!
    let env = HostEnvironment(arch: .arm64, osVersion: "15.1")
    let feed = URL(string: "https://updates.example.test/appcast.xml")!

    func json(serial: Int = 2, expires: String = "2027-06-30T00:00:00Z", fixes: String) -> Data {
        Data(#"{"version":1,"serial":\#(serial),"expires":"\#(expires)","fixes":[\#(fixes)]}"#.utf8)
    }
    func sign(_ data: Data, context: Data = SecurityFixList.signingContext) throws -> String {
        try key.signature(for: context + data).base64EncodedString() + "\n"
    }
    func refused(_ data: Data) -> Bool {
        if case .failure(let error) = Result(catching: { try SecurityFixList.decode(data) }), error is SecurityFixList.Invalid { return true }
        return false
    }
    let fix = #"{"bundleID":"com.example.app","fixedIn":"2.4.1","note":"CVE-2026-0001"}"#

    check("security fixes: decodes entries and matches only updates that cross a fixed version") {
        let list = try SecurityFixList.decode(json(fixes: fix + #",{"bundleID":"com.example.app","fixedIn":"3.0.2"}"#))
        try expectEqual(list.serial, 2)
        try expect(list.isSecurityFix(bundleID: "com.example.app", installed: "2.4.0", offered: "2.4.1"), "exact fixed version")
        try expect(list.isSecurityFix(bundleID: "com.example.app", installed: "2.0", offered: "2.5"), "newer than the fix")
        try expect(list.isSecurityFix(bundleID: "com.example.app", installed: "3.0.1", offered: "3.1"), "second listed fix")
        try expect(list.isSecurityFix(bundleID: "com.example.app", installed: nil, offered: "2.4.1"), "unreadable installed version")
        try expect(!list.isSecurityFix(bundleID: "com.example.app", installed: "2.4.1", offered: "2.5"), "already has the 2.4.1 fix")
        try expect(!list.isSecurityFix(bundleID: "com.example.app", installed: "2.3", offered: "2.4"), "offer below the fix")
        try expect(!list.isSecurityFix(bundleID: "com.example.other", installed: "1", offered: "9"), "another app")
        try expect(!list.isSecurityFix(bundleID: nil, installed: "1", offered: "9"), "no bundle ID")
        try expect(!SecurityFixList.empty.isSecurityFix(bundleID: "com.example.app", installed: "1", offered: "9"), "empty list")
    }
    check("security fixes: strict decoding refuses anything unexpected") {
        for bad in [#"{"bundleID":"com.example.app","fixedIn":"2.4.1","urgent":true}"#,
                    #"{"bundleID":"com.example.app"}"#,
                    #"{"bundleID":"com.example.app","fixedIn":""}"#,
                    #"{"bundleID":"com.example.app","fixedIn":2}"#,
                    #"{"bundleID":"com.example.app","fixedIn":"<script>"}"#,
                    #"{"bundleID":"not a bundle id","fixedIn":"1"}"#,
                    #"{"bundleID":"com.example.app","fixedIn":"1","note":5}"#,
                    fix + "," + fix] {
            try expect(refused(json(fixes: bad)), "accepted \(bad)")
        }
        for top in [#"{"version":2,"serial":1,"expires":"2027-01-01T00:00:00Z","fixes":[]}"#,
                    #"{"version":1,"serial":0,"expires":"2027-01-01T00:00:00Z","fixes":[]}"#,
                    #"{"version":1,"serial":1,"fixes":[]}"#,
                    #"{"version":1,"serial":1,"expires":"2027-01-01T00:00:00Z","apps":[]}"#] {
            try expect(refused(Data(top.utf8)), "accepted top level \(top)")
        }
    }
    check("security fixes: the signature covers its own context; expired lists are refused") {
        let data = json(fixes: fix)
        _ = try SecurityFixList.verified(data, signatureText: try sign(data), now: now, publicKeyBase64: publicKey)
        try expect(!SecurityFixList.verifySignature(data, signatureText: try sign(data, context: CuratedCatalogue.signingContext),
                                                    publicKeyBase64: publicKey), "a catalogue signature passed as a security fix list one")
        try expect(!SecurityFixList.verifySignature(data, signatureText: try sign(data, context: Data()), publicKeyBase64: publicKey),
                   "a release-style signature passed")
        try expect(!CuratedCatalogue.verifySignature(data, signatureText: try sign(data), publicKeyBase64: publicKey),
                   "a security fix list signature passed as a catalogue one")
        let old = json(expires: "2026-12-01T00:00:00Z", fixes: fix)
        let oldSignature = try sign(old)
        try expect((try? SecurityFixList.verified(old, signatureText: oldSignature, now: now, publicKeyBase64: publicKey)) == nil,
                   "an expired list was accepted")
    }

    func provider(_ fetcher: FakeFetcher, _ dir: URL, at time: Date = now) -> SecurityFixProvider {
        SecurityFixProvider(fetcher: fetcher, cacheDirectory: dir, publicKeyBase64: publicKey, now: { time })
    }
    func serving(_ data: Data, _ signature: String) -> FakeFetcher {
        FakeFetcher([SecurityFixList.url.absoluteString: .success(data), SecurityFixList.signatureURL.absoluteString: .success(Data(signature.utf8))])
    }
    func tempDir() -> URL { testTemporaryDirectory.appendingPathComponent("security-fixes-\(UUID().uuidString)") }
    func setCacheTime(_ dir: URL, _ time: Date) throws {
        for name in ["security-fixes.json", "security-fixes.json.sig"] {
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: dir.appendingPathComponent(name).path)
        }
    }
    check("security fixes provider: verified downloads are cached; replays, forgeries and failures fall back") {
        let dir = tempDir(), good = json(serial: 5, fixes: fix)
        try expectEqual(await provider(serving(good, try sign(good)), dir).securityFixes().serial, 5)
        try setCacheTime(dir, now)
        let offline = FakeFetcher()
        try expectEqual(await provider(offline, dir).securityFixes().serial, 5)
        try expectEqual(offline.requests, [], "a fresh cache was fetched again")
        let later = now.addingTimeInterval(SecurityFixProvider.ttl + 60)
        let older = json(serial: 4, fixes: "")
        try expectEqual(await provider(serving(older, try sign(older)), dir, at: later).securityFixes().serial, 5, "a replayed older list")
        let forged = json(serial: 9, fixes: "")
        try expectEqual(await provider(serving(forged, try sign(good)), dir, at: later).securityFixes().serial, 5, "a forged list")
        try expectEqual(await provider(FakeFetcher(), dir, at: later).securityFixes().serial, 5, "offline keeps the cache")
        try Data(json(serial: 7, fixes: "")).write(to: dir.appendingPathComponent("security-fixes.json"))
        try expectEqual(await provider(FakeFetcher(), dir, at: later).securityFixes(), .empty, "a cache changed on disk was trusted")
        try expectEqual(await provider(FakeFetcher(), tempDir()).securityFixes(), .empty)
    }
    check("repository security fix list: decodes, has not expired, and its signature (when present) verifies") {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("catalogue/security-fixes.json"))
        let list = try SecurityFixList.decode(data)
        try expect(list.expires.map { $0 > Date() } ?? false, "catalogue/security-fixes.json has expired: move \"expires\" on and re-sign")
        let sigURL = repoRoot.appendingPathComponent("catalogue/security-fixes.json.sig")
        if FileManager.default.fileExists(atPath: sigURL.path) {
            let text = try String(contentsOf: sigURL, encoding: .utf8)
            try expect(SecurityFixList.verifySignature(data, signatureText: text),
                       "security-fixes.json.sig does not match security-fixes.json: run ./scripts/sign-catalogue.sh")
        }
    }

    // MARK: Sparkle criticalUpdate

    func appcast(_ items: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\(items)</channel></rss>
        """.utf8)
    }
    func item(_ build: String, _ extra: String = "") -> String {
        """
        <item><sparkle:version>\(build)</sparkle:version><sparkle:shortVersionString>\(build).0</sparkle:shortVersionString>\(extra)
        <enclosure url="https://updates.example.test/App-\(build).zip" length="10" type="application/zip"/></item>
        """
    }
    func critical(_ data: Data, installed: String?) throws -> Bool {
        guard case .success(let offer) = SparkleResolver.parse(data, feed: feed, environment: env, installedBuild: installed) else {
            throw CheckFailure(description: "no offer")
        }
        return offer.critical
    }
    check("sparkle criticalUpdate: marks the offer for the installed versions it names") {
        try expect(try critical(appcast(item("20", "<sparkle:criticalUpdate/>")), installed: "10"), "plain criticalUpdate")
        try expect(try critical(appcast(item("20", "<sparkle:tags><sparkle:criticalUpdate/></sparkle:tags>")), installed: "10"),
                   "Sparkle 1 tags form")
        try expect(!(try critical(appcast(item("20")), installed: "10")), "no mark")
        let below = item("20", #"<sparkle:criticalUpdate sparkle:version="15"></sparkle:criticalUpdate>"#)
        try expect(try critical(appcast(below), installed: "10"), "installed below the critical version")
        try expect(!(try critical(appcast(below), installed: "15")), "installed at the critical version")
    }
    check("sparkle criticalUpdate: a skipped critical release in between still counts; older ones do not") {
        let between = appcast(item("30") + item("20", "<sparkle:criticalUpdate/>") + item("5", "<sparkle:criticalUpdate/>"))
        try expect(try critical(between, installed: "10"), "critical 20 between installed 10 and offered 30")
        try expect(!(try critical(between, installed: "20")), "the critical release is already installed")
        let ignoredDelta = appcast(item("30", "<sparkle:deltas><enclosure url=\"https://updates.example.test/d.delta\" sparkle:deltaFrom=\"10\"/><sparkle:criticalUpdate/></sparkle:deltas>"))
        try expect(!(try critical(ignoredDelta, installed: "10")), "a mark inside deltas counted")
    }
}
