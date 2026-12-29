import Foundation
import CryptoKit
@_spi(Testing) import UpdateSources

/// The signed list of apps to install: decoding, signatures, the daily download and its cache, icons, and the
/// repository's own copy.
func registerInstallCatalogueChecks() {
    let repoRoot = fixtureRoot.deletingLastPathComponent().deletingLastPathComponent()
    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let now = ISO8601DateFormatter().date(from: "2026-12-25T12:00:00Z")!
    let icon = Data("picture".utf8)
    func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    func tempDir() -> URL { testTemporaryDirectory.appendingPathComponent("install-catalogue-\(UUID().uuidString)") }
    func json(serial: Int = 2, expires: String = "2027-06-30T00:00:00Z", _ apps: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["version": 1, "serial": serial, "expires": expires, "apps": apps] as [String: Any])
    }
    func entry(_ changes: [String: Any?] = [:]) -> [String: Any] {
        var app: [String: Any] = ["name": "Example", "bundleID": "com.example.app", "teamID": "AAAAAAAAAA", "category": "Utilities",
                                  "description": ["en": "An example.", "zh-Hans": "示例。"], "source": ["homebrewCask": "example"], "icon": hex(icon)]
        for (key, value) in changes { app[key] = value }
        return app
    }
    func sign(_ data: Data, context: Data = InstallCatalogue.signingContext) throws -> Data {
        Data((try key.signature(for: context + data).base64EncodedString() + "\n").utf8)
    }
    func fetcher(_ data: Data, _ signature: Data, icon: Data? = nil) -> FakeFetcher {
        var responses: [String: Result<Data, FetchError>] = [InstallCatalogue.url.absoluteString: .success(data),
                                                              InstallCatalogue.signatureURL.absoluteString: .success(signature)]
        if let icon { responses["https://raw.githubusercontent.com/birdseeed/patched/main/catalogue/icons/com.example.app.png"] = .success(icon) }
        return FakeFetcher(responses)
    }
    func provider(_ fetcher: FakeFetcher, _ dir: URL, at time: Date = now) -> InstallCatalogueProvider {
        InstallCatalogueProvider(fetcher: fetcher, cacheDirectory: dir, publicKeyBase64: publicKey, now: { time })
    }

    check("install catalogue: every field and kind of source decodes") {
        let apps = try InstallCatalogue.decode(json([
            entry(["note": "x"]),
            entry(["bundleID": "com.example.two", "source": ["sparkle": "https://example.test/appcast.xml"], "description": ["en": "Two."], "icon": nil as Any?]),
            entry(["bundleID": "com.example.three", "source": ["github": "a/b", "assetPrefix": "Three-"]]),
        ])).apps
        try expectEqual(apps.map(\.source), [.homebrewCask(token: "example"), .sparkle(feed: URL(string: "https://example.test/appcast.xml")!),
                                             .githubRelease(repository: GitHubRepository("a/b")!, assetPrefix: "Three-")])
        try expectEqual(apps[0].teamID, "AAAAAAAAAA"); try expectEqual(apps[0].iconSHA256, hex(icon)); try expectEqual(apps[1].iconSHA256, nil)
        try expectEqual(apps[0].description(language: "zh-Hans"), "示例。")
        try expectEqual(apps[0].description(language: "fr"), "An example.")
        try expect(apps.allSatisfy { $0.packageApp == nil }, "an app without a package has one")
        try expectEqual(try InstallCatalogue.decode(json([entry(["packageApp": "Example App.app"])])).apps[0].packageApp, "Example App.app")
        try expectEqual(try InstallCatalogue.decode(json([entry(["packageApp": "Example.app", "packageID": "com.example.pkg"])])).apps[0].packageID, "com.example.pkg")
        try expectEqual(apps[1].description(language: "zh-Hans"), "Two.", "no translation falls back to English")
    }
    check("install catalogue: strict decoding") {
        let bad: [(String, [String: Any?])] = [
            ("no Team ID", ["teamID": nil as Any?]), ("a short Team ID", ["teamID": "AAAA"]), ("a lower-case Team ID", ["teamID": "aaaaaaaaaa"]),
            ("a Team ID with a line break", ["teamID": "AAAAAAAAAA\n"]), ("no bundle ID", ["bundleID": nil as Any?]), ("a bad bundle ID", ["bundleID": "../x"]),
            ("an empty name", ["name": ""]), ("a name on two lines", ["name": "a\nb"]), ("no category", ["category": nil as Any?]),
            ("no English", ["description": ["zh-Hans": "x"]]), ("an unknown language", ["description": ["en": "x", "xx": "x"]]),
            ("a long description", ["description": ["en": String(repeating: "x", count: 513)]]),
            ("no source", ["source": nil as Any?]), ("two sources", ["source": ["homebrewCask": "a", "github": "a/b"]]),
            ("an http feed", ["source": ["sparkle": "http://example.test/a.xml"]]), ("a feed with a password", ["source": ["sparkle": "https://a:b@example.test/a.xml"]]),
            ("a bad cask", ["source": ["homebrewCask": "../x"]]), ("a prefix without GitHub", ["source": ["homebrewCask": "a", "assetPrefix": "x"]]),
            ("a bad prefix", ["source": ["github": "a/b", "assetPrefix": "../x"]]), ("a bad icon", ["icon": "ABC"]), ("an unknown key", ["url": "x"]),
            ("a package app elsewhere", ["packageApp": "../Example.app"]), ("a package app in a folder", ["packageApp": "Folder/Example.app"]),
            ("a hidden package app", ["packageApp": ".Example.app"]), ("a package app that isn't one", ["packageApp": "Example.pkg"]),
            ("a package app on two lines", ["packageApp": "Example.app\n"]), ("an empty package app", ["packageApp": ".app"]),
            ("a package identifier without a package", ["packageID": "com.example.pkg"]),
            ("a bad package identifier", ["packageApp": "Example.app", "packageID": "../x"]),
        ]
        for (what, changes) in bad {
            try expect((try? InstallCatalogue.decode(json([entry(changes)]))) == nil, "accepted \(what)")
        }
        try expect((try? InstallCatalogue.decode(json([entry(), entry(["bundleID": "com.Example.App"])]))) == nil, "accepted a duplicate")
        try expect((try? InstallCatalogue.decode(json(serial: 0, [entry()]))) == nil, "accepted serial 0")
        try expect((try? InstallCatalogue.decode(json(expires: "soon", [entry()]))) == nil, "accepted a bad date")
    }
    check("install catalogue: no other list's signature passes for it") {
        let data = json([entry()])
        for other in [CuratedCatalogue.signingContext, SecurityFixList.signingContext, GitHubAppList.signingContext, Data()] {
            let signature = String(decoding: try sign(data, context: other), as: UTF8.self)
            try expect(!InstallCatalogue.verifySignature(data, signatureText: signature, publicKeyBase64: publicKey), "another file's signature passed")
        }
        let signature = String(decoding: try sign(data), as: UTF8.self)
        try expect(InstallCatalogue.verifySignature(data, signatureText: signature, publicKeyBase64: publicKey), "its own signature failed")
        try expect(!InstallCatalogue.verifySignature(data + Data(" ".utf8), signatureText: signature, publicKeyBase64: publicKey), "changed bytes passed")
        try expect(!InstallCatalogue.verifySignature(data, signatureText: signature), "a test key passed for the release key")
    }
    check("install catalogue: nothing is downloaded until asked, then at most once a day") {
        let data = json(serial: 5, [entry()]), dir = tempDir(), net = fetcher(data, try sign(data))
        let first = provider(net, dir)
        let unasked = await first.catalogue(fetching: false)
        try expect(unasked == nil, "a list from nowhere")
        try expectEqual(net.requests, [], "downloaded without being asked")
        try expectEqual(await first.catalogue(fetching: true)?.serial, 5)
        try expectEqual(await first.catalogue(fetching: true)?.serial, 5)
        try expectEqual(net.requests.count, 2, "downloaded again within a day")
        // Another run of Patched reads the kept copy.
        for name in ["install-catalogue.json", "install-catalogue.json.sig"] {
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dir.appendingPathComponent(name).path)
        }
        let offline = FakeFetcher()
        try expectEqual(await provider(offline, dir).catalogue(fetching: true)?.serial, 5)
        try expectEqual(offline.requests, [])
        let later = now.addingTimeInterval(InstallCatalogueProvider.ttl + 60)
        try expectEqual(await provider(offline, dir, at: later).catalogue(fetching: false)?.serial, 5)
        try expectEqual(offline.requests, [])
        try expectEqual(await provider(offline, dir, at: later).catalogue(fetching: true)?.serial, 5, "the kept copy when a download fails")
        try expectEqual(offline.requests.count, 1)
    }
    check("install catalogue: the signed list is handed over only for an app whose package it identifies") {
        let data = json([entry(["packageApp": "Example.app", "packageID": "com.example.pkg"]),
                         entry(["bundleID": "com.example.two", "packageApp": "Two.app"])]), dir = tempDir()
        let net = fetcher(data, try sign(data)), list = provider(net, dir)
        let unfetched = await list.signedList(identifyingPackageOf: "com.example.app", fetching: false)
        try expect(unfetched == nil && net.requests.isEmpty, "used the network when told not to")
        try expectEqual(await list.signedList(identifyingPackageOf: "com.example.app", fetching: true)?.data, data)
        try expectEqual(await provider(FakeFetcher(), dir).signedList(identifyingPackageOf: "com.example.app", fetching: false)?.data, data, "the kept copy")
        for id in ["com.example.two", "com.example.pkg", "com.example.other"] {
            let found = await list.signedList(identifyingPackageOf: id, fetching: true)
            try expect(found == nil, id)
        }
    }
    check("install catalogue: forged, older and expired lists are not used") {
        let good = json(serial: 5, [entry()]), dir = tempDir()
        _ = await provider(fetcher(good, try sign(good)), dir).catalogue(fetching: true)
        for name in ["install-catalogue.json", "install-catalogue.json.sig"] {
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dir.appendingPathComponent(name).path)
        }
        let later = now.addingTimeInterval(InstallCatalogueProvider.ttl + 60)
        let older = json(serial: 4, []), forged = json(serial: 9, []), expired = json(serial: 9, expires: "2026-12-01T00:00:00Z", [])
        try expectEqual(await provider(fetcher(older, try sign(older)), dir, at: later).catalogue(fetching: true)?.serial, 5, "a replayed older list")
        try expectEqual(await provider(fetcher(forged, try sign(good)), dir, at: later).catalogue(fetching: true)?.serial, 5, "a forged list")
        try expectEqual(await provider(fetcher(expired, try sign(expired)), dir, at: later).catalogue(fetching: true)?.serial, 5, "an expired list")
        // The kept copy is checked again each time: once it expires, or if it is changed, it is no longer used.
        let muchLater = ISO8601DateFormatter().date(from: "2027-07-01T00:00:00Z")!
        let afterExpiry = await provider(FakeFetcher(), dir, at: muchLater).catalogue(fetching: true)
        try expect(afterExpiry == nil, "an expired kept copy")
        try forged.write(to: dir.appendingPathComponent("install-catalogue.json"))
        let afterChange = await provider(FakeFetcher(), dir).catalogue(fetching: true)
        try expect(afterChange == nil, "a changed kept copy")
    }
    check("install catalogue: an icon is used only when it is the one the signed list names, and is downloaded once") {
        let data = json([entry()]), app = try InstallCatalogue.decode(data).apps[0], dir = tempDir()
        let net = fetcher(data, try sign(data), icon: icon)
        try expectEqual(await provider(net, dir).icon(for: app), icon)
        try expectEqual(await provider(net, dir).icon(for: app), icon)
        try expectEqual(net.requests.count, 1); try expectEqual(net.maxBytesSeen, [InstallCatalogue.maxIconBytes])
        let otherPicture = try await provider(fetcher(data, try sign(data), icon: Data("other".utf8)), tempDir()).icon(for: app)
        try expect(otherPicture == nil, "another picture was used")
        let kept = dir.appendingPathComponent("catalogue-icons").appendingPathComponent(hex(icon) + ".png")
        try Data("other".utf8).write(to: kept)
        let changedPicture = await provider(FakeFetcher(), dir).icon(for: app)
        try expect(changedPicture == nil, "a changed kept picture was used")
    }
    check("repository install catalogue: decodes, has not expired, its icons match, and its signature (when present) verifies") {
        let folder = repoRoot.appendingPathComponent("catalogue")
        let data = try Data(contentsOf: folder.appendingPathComponent("install-catalogue.json"))
        let list = try InstallCatalogue.decode(data)
        try expect(list.expires > Date(), "catalogue/install-catalogue.json has expired: move \"expires\" on and re-sign")
        let categories: Set = ["Browsers", "Communication", "Productivity", "Developer tools", "Media", "Design", "Security", "Utilities", "AI"]
        for app in list.apps {
            try expect(categories.contains(app.category), "\(app.name): a category Patched can't translate, \(app.category)")
            try expect(app.descriptions["zh-Hans"] != nil, "\(app.name): no Chinese description")
            try expect(!app.descriptions.values.contains { $0.contains("\u{2014}") }, "\(app.name): em dash")
            let picture = try Data(contentsOf: folder.appendingPathComponent("icons/\(app.bundleID).png"))
            try expect(picture.count <= InstallCatalogue.maxIconBytes, "\(app.name): icon too large")
            try expectEqual(app.iconSHA256, hex(picture), "\(app.name): icon")
        }
        let icons = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("icons").path).filter { $0.hasSuffix(".png") }
        try expectEqual(Set(icons), Set(list.apps.map { $0.bundleID + ".png" }), "icons that no app uses, or that are missing")
        let sigURL = folder.appendingPathComponent("install-catalogue.json.sig")
        if FileManager.default.fileExists(atPath: sigURL.path) {
            try expect(InstallCatalogue.verifySignature(data, signatureText: try String(contentsOf: sigURL, encoding: .utf8)),
                       "install-catalogue.json.sig does not match install-catalogue.json: run ./scripts/sign-catalogue.sh")
        }
    }
}
