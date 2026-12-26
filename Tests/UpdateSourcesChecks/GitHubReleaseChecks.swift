import Foundation
import CryptoKit
@_spi(Testing) import UpdateSources

/// Apps released on GitHub: the signed list, reading a release, choosing its file, the request limit, and the checker's use of them.
func registerGitHubReleaseChecks() {
    let repoRoot = fixtureRoot.deletingLastPathComponent().deletingLastPathComponent()
    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let now = ISO8601DateFormatter().date(from: "2026-12-25T12:00:00Z")!
    let repo = GitHubRepository("Example-Org/example-app")!
    let digest = String(repeating: "ab", count: 32)

    func asset(_ name: String, tag: String = "v2.0.1", digest: String? = nil, state: String = "uploaded", size: Int = 1234,
               base: String = "https://github.com/Example-Org/example-app/releases/download/") -> [String: Any] {
        ["name": name, "state": state, "size": size, "digest": digest.map { "sha256:" + $0 } ?? NSNull(), "browser_download_url": base + tag + "/" + name]
    }
    func release(tag: String = "v2.0.1", draft: Bool = false, prerelease: Bool = false, repository: String = "Example-Org/example-app",
                 _ assets: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": assets,
                                                     "html_url": "https://github.com/\(repository)/releases/tag/\(tag)"] as [String: Any])
    }
    func parse(_ data: Data, prefix: String? = nil, _ environment: HostEnvironment = arm) -> Result<UpdateOffer, RefusalReason> {
        GitHubReleaseResolver.parse(data, repository: repo, assetPrefix: prefix, environment: environment)
    }
    func chosen(_ names: [String], prefix: String? = nil, _ environment: HostEnvironment = arm) throws -> String {
        try sparkleOffer(parse(release(names.map { asset($0) }), prefix: prefix, environment)).downloadURL.lastPathComponent
    }

    check("github: repository names are exactly owner/name") {
        for good in ["Jamf-Concepts/jamf-compliance-editor", "a/b", "A1/x.y_z-1"] { try expectEqual(GitHubRepository(good)?.description, good) }
        for bad in ["", "a", "a/", "/b", "a/b/c", "a/..", "a/.", "-a/b", "a b/c", "a/b?x", "a/b#c", "a%2f/b", "https://github.com/a/b", "a/b\n", "a_b/c"] {
            try expect(GitHubRepository(bad) == nil, "accepted \(bad)")
        }
        try expectEqual(repo.latestReleaseURL.absoluteString, "https://api.github.com/repos/Example-Org/example-app/releases/latest")
    }
    check("github: a release gives the version, file, size and digest") {
        let offer = try sparkleOffer(parse(release([asset("Example.dmg", digest: digest)])))
        try expectEqual(offer.displayVersion, "2.0.1"); try expectEqual(offer.sha256, digest); try expectEqual(offer.length, 1234)
        try expectEqual(offer.format, .dmg); try expectEqual(offer.source, .githubRelease(repository: repo))
        try expectEqual(offer.source.kind, "github"); try expectEqual(offer.source.locator, "Example-Org/example-app")
        try expect(try sparkleOffer(parse(release([asset("Example.pkg")]))).installsPackage, "a package is not marked as one")
        try expect(try sparkleOffer(parse(release([asset("Example.pkg")]))).sha256 == nil, "a digest from nowhere")
    }
    check("github: drafts, prereleases, other repositories and malformed records are refused") {
        let file = asset("Example.dmg")
        try expectEqual(try refusal(parse(release(draft: true, [file]))), .noCompatibleItem)
        try expectEqual(try refusal(parse(release(prerelease: true, [file]))), .noCompatibleItem)
        try expectEqual(try refusal(parse(release([]))), .noCompatibleItem)
        try expectEqual(try refusal(parse(release([asset("Example.dmg", state: "starter")]))), .noCompatibleItem)
        try expectEqual(try refusal(parse(release(repository: "Someone-Else/example-app", [file]))).code, "invalid_source")
        for base in ["https://github.com/Someone-Else/example-app/releases/download/", "https://example.test/", "http://github.com/Example-Org/example-app/releases/download/",
                     "https://github.com.example.test/Example-Org/example-app/releases/download/"] {
            try expectEqual(try refusal(parse(release([asset("Example.dmg", base: base)]))).code, "malformed_feed", base)
        }
        try expectEqual(try refusal(parse(release([asset("Example.dmg", digest: "abc")]))).code, "malformed_feed")
        try expectEqual(try refusal(parse(release([asset("Example.dmg", size: 0)]))).code, "malformed_feed")
        try expectEqual(try refusal(parse(Data("[]".utf8))).code, "malformed_feed")
        // Names are not case-sensitive on GitHub.
        _ = try sparkleOffer(parse(release(repository: "example-org/Example-App", [file])))
    }
    check("github: versions come from tags that are plain versions") {
        for (tag, version) in [("v1.5", "1.5"), ("1.5.0", "1.5.0"), ("V2.0.2", "2.0.2"), ("release-3.1", "3.1"), ("release/3.1", "3.1"),
                               ("version 4", "4"), ("example-app-2.0", "2.0"), ("Example-App_v2.0", "2.0"), ("v.1.2", "1.2")] {
            try expectEqual(GitHubReleaseResolver.version(fromTag: tag, repository: repo), version, tag)
        }
        for tag in ["latest", "v2.0-beta.1", "2.0.1-hotfix", "2.0b3", "other-2.0", "1..2", "v", "1.2.", "1.2\n"] {
            try expect(GitHubReleaseResolver.version(fromTag: tag, repository: repo) == nil, "accepted \(tag)")
        }
        try expectEqual(try refusal(parse(release(tag: "nightly", [asset("Example.dmg", tag: "nightly")]))).code, "unversioned")
    }
    check("github: picks the file for this Mac, and never guesses between two") {
        let both = ["Example-arm64.dmg", "Example-x64.dmg"]
        try expectEqual(try chosen(both), "Example-arm64.dmg"); try expectEqual(try chosen(both, intel), "Example-x64.dmg")
        try expectEqual(try chosen(["Example-intel.zip", "Example-universal.zip"]), "Example-universal.zip")
        try expectEqual(try chosen(["Example-Apple-Silicon.zip", "Example.zip"], intel), "Example.zip")
        try expectEqual(try chosen(["Example.pkg", "Example.zip", "Example.dmg"]), "Example.dmg")
        try expectEqual(try chosen(["Example-Windows.zip", "Example-linux-x64.zip", "Example.dSYM.zip", "Example-macOS.zip", "Example.zip.sha256"]), "Example-macOS.zip")
        try expectEqual(try refusal(parse(release([asset("Example-x86_64.dmg")]))), .noCompatibleItem)
        try expectEqual(try refusal(parse(release([asset("Example.zip"), asset("Other.zip")]))).code, "invalid_source")
        try expectEqual(try chosen(["Example-2.zip", "Other-2.zip"], prefix: "other"), "Other-2.zip")
        try expectEqual(try refusal(parse(release([asset("Example.zip")]), prefix: "Missing")), .noCompatibleItem)
    }

    // MARK: Requests and GitHub's limit

    let url = repo.latestReleaseURL.absoluteString
    let good = release([asset("Example.dmg")])
    func tempDir() -> URL { testTemporaryDirectory.appendingPathComponent("github-\(UUID().uuidString)") }
    func age(_ dir: URL, _ time: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: dir.appendingPathComponent("github-releases/example-org_example-app.json").path)
    }
    check("github store: a record is reused for a few minutes, then asked for again") {
        let dir = tempDir(), first = FakeFetcher([url: .success(good)])
        let store = GitHubReleaseStore(fetcher: first, cacheDirectory: dir, now: { now })
        for _ in 0..<2 { try expectEqual(try await store.latest(repo).get(), good) }
        try expectEqual(first.requests.count, 1)
        try age(dir, now)
        let later = FakeFetcher([url: .success(good)])
        _ = await GitHubReleaseStore(fetcher: later, cacheDirectory: dir, now: { now.addingTimeInterval(GitHubReleaseStore.freshFor - 1) }).latest(repo)
        try expectEqual(later.requests.count, 0)
        _ = await GitHubReleaseStore(fetcher: later, cacheDirectory: dir, now: { now.addingTimeInterval(GitHubReleaseStore.freshFor + 1) }).latest(repo)
        try expectEqual(later.requests.count, 1)
    }
    check("github store: at the request limit it uses the last good record and stops asking for a while") {
        let dir = tempDir()
        _ = await GitHubReleaseStore(fetcher: FakeFetcher([url: .success(good)]), cacheDirectory: dir, now: { now }).latest(repo)
        for code in [403, 429] {
            try age(dir, now)
            let limited = FakeFetcher([url: .failure(.http(code))])
            let store = GitHubReleaseStore(fetcher: limited, cacheDirectory: dir, now: { now.addingTimeInterval(3600) })
            for _ in 0..<3 { try expectEqual(try await store.latest(repo).get(), good) }
            try expectEqual(limited.requests.count, 1)
            let old = GitHubReleaseStore(fetcher: limited, cacheDirectory: dir, now: { now.addingTimeInterval(GitHubReleaseStore.usableFor + 1) })
            try expectEqual(await old.latest(repo), .failure(.rateLimited("GitHub")), "a week-old record")
        }
        try expectEqual(await GitHubReleaseStore(fetcher: FakeFetcher([url: .failure(.http(403))])).latest(repo), .failure(.rateLimited("GitHub")))
    }
    check("github store: other failures are reported, not papered over") {
        let dir = tempDir()
        _ = await GitHubReleaseStore(fetcher: FakeFetcher([url: .success(good)]), cacheDirectory: dir, now: { now }).latest(repo)
        try age(dir, now)
        let later = { @Sendable in now.addingTimeInterval(3600) }
        try expectEqual(await GitHubReleaseStore(fetcher: FakeFetcher(), cacheDirectory: dir, now: later).latest(repo), .failure(.network("HTTP 404")))
        try expectEqual(await GitHubReleaseStore(fetcher: FakeFetcher([url: .failure(.offline("x"))]), cacheDirectory: dir, now: later).latest(repo), .failure(.offline("x")))
        // Something that is not a release is never kept.
        let junk = Data("{}".utf8), junkDir = tempDir()
        _ = await GitHubReleaseStore(fetcher: FakeFetcher([url: .success(junk)]), cacheDirectory: junkDir, now: { now }).latest(repo)
        try expect(!FileManager.default.fileExists(atPath: junkDir.appendingPathComponent("github-releases").path), "kept a record that is not a release")
    }

    // MARK: The checker

    func checker(_ fetcher: FakeFetcher, catalogue: UserCatalogue = .empty, curated: CuratedCatalogue? = nil,
                 list: GitHubAppList? = nil) -> UpdateChecker {
        struct Fixed: CuratedCatalogueProviding { let value: CuratedCatalogue; func catalogue() async -> CuratedCatalogue { value } }
        return UpdateChecker(fetcher: fetcher, caskIndex: CaskIndexProvider(fetcher: FakeFetcher(), cacheDirectory: tempDir()), catalogue: catalogue,
                             environment: arm, teamID: { _ in "TEAM123456" }, curated: curated.map(Fixed.init), githubApps: list.map(StaticGitHubAppsProvider.init))
    }
    let list = GitHubAppList(serial: 1, expires: nil, sources: ["com.example.app": .githubRelease(repository: repo)])
    check("github: a listed app is offered its release, and is up to date once it has it") {
        let world = FakeFetcher([url: .success(good)])
        let old = await checker(world, list: list).checkOne(app(short: "2.0", build: "7"))
        guard case .updateAvailable(let offer) = old.result else { throw CheckFailure(description: "\(old.result)") }
        try expectEqual(offer.displayVersion, "2.0.1"); try expect(old.installable && !old.lowConfidence, "not installable")
        try expectEqual(await checker(world, list: list).checkOne(app(short: "2.0.1", build: "8")).result, .upToDate)
        try expectEqual(await checker(world, list: list).checkOne(app(short: "2.1", build: "9")).result, .upToDate, "a downgrade was offered")
        try expectEqual((await checker(world, list: list).check([app(short: "2.0")])).first?.source?.kind, "github")
        try expectEqual(await checker(world).checkOne(app("Unknown Thing")).result, .noSource, "an unlisted app was looked up")
    }
    check("github: the user's catalogue and the curated catalogue win over the list") {
        let feedSource = UpdateSource.sparkle(feed: URL(string: sparkleFeedURL)!)
        let world = FakeFetcher([url: .success(good), sparkleFeedURL: .success(try fixture("appcast-realistic.xml"))])
        try expectEqual(await checker(world, catalogue: UserCatalogue(entries: ["com.example.app": .source(feedSource)]), list: list).checkOne(app()).source, feedSource)
        try expectEqual(await checker(world, curated: CuratedCatalogue(serial: 1, expires: nil, feeds: ["com.example.app": feedSource]), list: list).checkOne(app()).source, feedSource)
        let none = await checker(world, curated: CuratedCatalogue(serial: 1, expires: nil, feeds: [:], noSource: ["com.example.app"]), list: list).checkOne(app())
        try expectEqual(none.noSourceReason, .updatedElsewhere)
        let mine = try UserCatalogue.decode(Data(#"{"version":1,"apps":[{"bundleID":"com.example.app","source":{"github":"Example-Org/example-app"}}]}"#.utf8))
        try expectEqual(await checker(world, catalogue: mine).checkOne(app()).source, .githubRelease(repository: repo))
        try expect((try? UserCatalogue.decode(Data(#"{"version":1,"apps":[{"bundleID":"com.example.app","source":{"github":"https://github.com/a/b"}}]}"#.utf8))) == nil, "a URL as a repository")
    }
    check("github: an app that pins a Sparkle key is never installed from an unsigned release") {
        let outcome = await checker(FakeFetcher([url: .success(good)]), list: list).checkOne(app(short: "2.0", key: edKey))
        try expect(!outcome.installable, "installable without the developer's signature"); try expectEqual(outcome.edSignatureBlock, .signatureMissing)
    }

    // MARK: The signed list

    func json(serial: Int = 2, expires: String = "2027-06-30T00:00:00Z", apps: String) -> Data {
        Data(#"{"version":1,"serial":\#(serial),"expires":"\#(expires)","apps":[\#(apps)]}"#.utf8)
    }
    func sign(_ data: Data, context: Data = GitHubAppList.signingContext) throws -> String {
        try key.signature(for: context + data).base64EncodedString() + "\n"
    }
    let entry = #"{"bundleID":"com.example.app","repository":"Example-Org/example-app","note":"x"}"#
    check("github list: strict decoding") {
        let decoded = try GitHubAppList.decode(json(apps: entry + #",{"bundleID":"com.example.two","repository":"a/b","assetPrefix":"Two-"}"#))
        try expectEqual(decoded.sources, ["com.example.app": .githubRelease(repository: repo),
                                          "com.example.two": .githubRelease(repository: GitHubRepository("a/b")!, assetPrefix: "Two-")])
        for bad in [#"{"bundleID":"com.example.app"}"#, #"{"bundleID":"com.example.app","repository":"https://github.com/a/b"}"#,
                    #"{"bundleID":"not a bundle id","repository":"a/b"}"#, #"{"bundleID":"com.example.app","repository":"a/b","teamID":"X"}"#,
                    #"{"bundleID":"com.example.app","repository":"a/b","assetPrefix":""}"#, #"{"bundleID":"com.example.app","repository":"a/b","assetPrefix":"../x"}"#,
                    entry + "," + entry] {
            try expect((try? GitHubAppList.decode(json(apps: bad))) == nil, "accepted \(bad)")
        }
        try expect((try? GitHubAppList.decode(json(serial: 0, apps: entry))) == nil, "serial 0")
    }
    check("github list: signatures cover its own context; expired, forged and older lists are not used") {
        let data = json(serial: 5, apps: entry)
        for other in [CuratedCatalogue.signingContext, SecurityFixList.signingContext, Data()] {
            try expect(!GitHubAppList.verifySignature(data, signatureText: try sign(data, context: other), publicKeyBase64: publicKey), "another file's signature passed")
        }
        func provider(_ data: Data, _ signature: String, _ dir: URL, at time: Date = now) -> GitHubAppsProvider {
            GitHubAppsProvider(fetcher: FakeFetcher([GitHubAppList.url.absoluteString: .success(data), GitHubAppList.signatureURL.absoluteString: .success(Data(signature.utf8))]),
                               cacheDirectory: dir, publicKeyBase64: publicKey, now: { time })
        }
        let dir = tempDir(), later = now.addingTimeInterval(GitHubAppsProvider.ttl + 60)
        try expectEqual(await provider(data, try sign(data), dir).githubApps().serial, 5)
        for name in ["github-apps.json", "github-apps.json.sig"] {
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dir.appendingPathComponent(name).path)
        }
        let older = json(serial: 4, apps: ""), forged = json(serial: 9, apps: ""), expired = json(serial: 9, expires: "2026-12-01T00:00:00Z", apps: "")
        try expectEqual(await provider(older, try sign(older), dir, at: later).githubApps().serial, 5, "a replayed older list")
        try expectEqual(await provider(forged, try sign(data), dir, at: later).githubApps().serial, 5, "a forged list")
        try expectEqual(await provider(expired, try sign(expired), dir, at: later).githubApps().serial, 5, "an expired list")
        try expectEqual(await provider(forged, "x", tempDir()).githubApps(), .baseline, "nothing verified yet")
    }
    check("repository GitHub app list: decodes, covers the built-in list, has not expired, and its signature (when present) verifies") {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("catalogue/github-apps.json"))
        let list = try GitHubAppList.decode(data)
        try expect(list.expires.map { $0 > Date() } ?? false, "catalogue/github-apps.json has expired: move \"expires\" on and re-sign")
        for (id, source) in GitHubAppList.baseline.sources { try expectEqual(list.sources[id], source, id) }
        let sigURL = repoRoot.appendingPathComponent("catalogue/github-apps.json.sig")
        if FileManager.default.fileExists(atPath: sigURL.path) {
            try expect(GitHubAppList.verifySignature(data, signatureText: try String(contentsOf: sigURL, encoding: .utf8)),
                       "github-apps.json.sig does not match github-apps.json: run ./scripts/sign-catalogue.sh")
        }
    }
}
