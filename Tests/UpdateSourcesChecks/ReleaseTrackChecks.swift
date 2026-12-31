import Foundation
@_spi(Testing) import UpdateSources

/// Long-term and test versions that share the regular version's name and bundle ID stay on their own line. Versions and
/// `application.ini` lines are those of the real downloads on 31 December 2026.
func registerReleaseTrackChecks() {
    func ini(_ remoting: String, _ repository: String) -> Data {
        Data("; comment\n[App]\nVendor=Mozilla\nRemotingName=\(remoting)\nVersion=1.0\nSourceRepository=https://hg.mozilla.org/releases/\(repository)\n[Gecko]\nMinVersion=1.0\n".utf8)
    }
    let esrINI = ini("firefox-esr", "mozilla-esr153"), releaseINI = ini("firefox", "mozilla-release"), betaINI = ini("firefox-beta", "mozilla-beta")
    func caskJSON(_ token: String, _ version: String, app: String, quit: String?) -> [String: Any] {
        var artifacts: [[String: Any]] = [["app": [app]]]
        if let quit { artifacts.append(["uninstall": [["quit": quit]]]) }
        return ["token": token, "name": [token], "version": version, "url": "https://x.test/\(token).dmg",
                "sha256": String(repeating: "a", count: 64), "artifacts": artifacts]
    }
    typealias Cask = (token: String, version: String, app: String, quit: String?)
    let casks: [Cask] = [
        ("firefox", "162.0.2", "Firefox.app", "org.mozilla.firefox"), ("firefox@esr", "153.9.0", "Firefox.app", "org.mozilla.firefox"),
        ("firefox@beta", "163.0b7", "Firefox.app", nil),
        ("thunderbird", "162.0", "Thunderbird.app", "org.mozilla.thunderbird"), ("thunderbird@esr", "153.9.0esr", "Thunderbird.app", "org.mozilla.thunderbird"),
        ("blender", "5.3.1", "Blender.app", nil), ("blender@lts", "5.2.6", "Blender.app", nil),
        ("1password", "8.12.50", "1Password.app", "com.1password.1password"),
        ("1password@beta", "8.12.51-3.BETA", "1Password.app", "com.1password.1password"),
        ("1password@nightly", "latest", "1Password.app", "com.1password.1password"),
        ("snitch", "7.0", "Snitch.app", "test.snitch"), ("snitch@nightly", "6.5.2,7400", "Snitch.app", "test.snitch"),
        ("bbedit", "16.1.1", "BBEdit.app", "com.barebones.bbedit"), ("bbedit@14", "14.6.9", "BBEdit.app", "com.barebones.bbedit"),
        ("lonely", "2.1", "Lonely.app", "test.lonely"),
    ]
    struct Setup { let checker: UpdateChecker; let fetcher: FakeFetcher }
    func setup(_ changes: [String: String] = [:], builtIn: [String: UpdateSource] = [:], catalogue: UserCatalogue = .empty,
               homebrew: HomebrewInventory = .empty) throws -> Setup {
        let all = casks.map { caskJSON($0.token, changes[$0.token] ?? $0.version, app: $0.app, quit: $0.quit) }
        var responses: [String: Result<Data, FetchError>] = [:]
        for cask in all { responses[HomebrewResolver.apiBase + (cask["token"] as! String) + ".json"] = .success(try JSONSerialization.data(withJSONObject: cask)) }
        let index = FakeFetcher([CaskIndexProvider.url.absoluteString: .success(try JSONSerialization.data(withJSONObject: all))])
        let fetcher = FakeFetcher(responses)
        let directory = testTemporaryDirectory.appendingPathComponent("track-\(UUID().uuidString)")
        return Setup(checker: UpdateChecker(fetcher: fetcher, caskIndex: CaskIndexProvider(fetcher: index, cacheDirectory: directory), catalogue: catalogue,
                                            builtIn: builtIn, environment: arm, teamID: { _ in "TEAM123456" }, storeCountry: "gb", homebrew: { homebrew }), fetcher: fetcher)
    }
    func copy(_ name: String, _ id: String, _ version: String, build: String = "1", ini: Data? = nil, marker: Bool = false,
              electron: Data? = nil, feed: String? = nil) -> InstalledApp {
        InstalledApp(name: name, path: "/Applications/\(name).app", bundleID: id, shortVersion: version, build: build,
                     sparkleFeed: feed, electronConfig: electron, applicationINI: ini, hasTestMarker: marker)
    }
    func firefox(_ version: String, _ ini: Data?) -> InstalledApp { copy("Firefox", "org.mozilla.firefox", version, ini: ini) }
    func offered(_ outcome: AppCheckOutcome) -> String? {
        if case .updateAvailable(let offer) = outcome.result { return offer.displayVersion }
        return nil
    }
    func record(_ token: String, _ version: String, _ app: String) -> HomebrewInventory {
        HomebrewInventory(records: [HomebrewCaskRecord(token: token, version: version, tap: HomebrewCaskRecord.mainTap, prefix: "/opt/homebrew",
                                                       appPaths: ["/Applications/" + app])])
    }

    check("release line: application.ini tells ESR, beta and release apart, and nothing else is guessed") {
        try expectEqual(MozillaTrack(applicationINI: esrINI), .esr); try expectEqual(MozillaTrack(applicationINI: releaseINI), .release)
        try expectEqual(MozillaTrack(applicationINI: betaINI), .beta)
        try expectEqual(MozillaTrack(applicationINI: ini("thunderbird-esr", "comm-esr153")), .esr)
        // Either marker is enough, so an older ESR (which called itself "firefox") and a moved repository are both known.
        try expectEqual(MozillaTrack(applicationINI: ini("firefox", "mozilla-esr115")), .esr)
        try expectEqual(MozillaTrack(applicationINI: ini("firefox-esr", "somewhere-else")), .esr)
        try expectEqual(MozillaTrack(applicationINI: ini("firefox-nightly", "mozilla-central")), nil)
        try expectEqual(MozillaTrack(applicationINI: Data()), nil); try expectEqual(MozillaTrack(applicationINI: Data([0xFF, 0xFE])), nil)
    }
    check("release line: Firefox ESR is only ever offered ESR, and regular Firefox is unaffected") {
        let s = try setup()
        let current = await s.checker.checkOne(firefox("153.9.0", esrINI))
        try expectEqual(current.result, .upToDate); try expectEqual(current.source, .homebrewCask(token: "firefox@esr"))
        try expect(!s.fetcher.requests.contains { $0.hasSuffix("/firefox.json") }, "the regular release was looked up for an ESR copy")
        let behind = await s.checker.checkOne(firefox("153.8.0", esrINI))
        try expectEqual(offered(behind), "153.9.0"); try expectEqual(behind.majorUpgrade, nil); try expect(behind.installable, "ESR update not installable")
        let regular = await s.checker.checkOne(firefox("161.0", releaseINI))
        try expectEqual(offered(regular), "162.0.2"); try expectEqual(regular.source, .homebrewCask(token: "firefox"))
        try expectEqual(regular.majorUpgrade, nil); try expect(regular.installable, "regular Firefox not installable")
    }
    check("release line: a new ESR generation is an upgrade") {
        let next = await (try setup(["firefox@esr": "165.3.0", "thunderbird@esr": "165.3.0esr"])).checker
        try expectEqual(await next.checkOne(firefox("153.9.0", esrINI)).majorUpgrade, .newMajorVersion(from: "153.9.0", to: "165.3.0"))
        let mail = await next.checkOne(copy("Thunderbird", "org.mozilla.thunderbird", "153.9.0", ini: ini("thunderbird-esr", "comm-esr153")))
        try expectEqual(mail.majorUpgrade, .newMajorVersion(from: "153.9.0", to: "165.3.0"))
    }
    check("release line: Thunderbird ESR, whose cask adds \"esr\" to the version, compares and matches as the app does") {
        let s = try setup(), mailINI = ini("thunderbird-esr", "comm-esr153")
        try expectEqual(await s.checker.checkOne(copy("Thunderbird", "org.mozilla.thunderbird", "153.9.0", ini: mailINI)).result, .upToDate)
        let behind = await s.checker.checkOne(copy("Thunderbird", "org.mozilla.thunderbird", "153.8.1", ini: mailINI))
        guard case .updateAvailable(let offer) = behind.result else { throw CheckFailure(description: "no ESR offer: \(behind.result)") }
        try expectEqual(offer.displayVersion, "153.9.0")
        try expect(SourceVersioning.matchesOffer(offer, short: "153.9.0", build: "15326.12.7"), "the ESR download would be refused")
        try expectEqual(HomebrewResolver.mozillaVersion("1.0esr", token: "other@esr"), "1.0esr", "another app's version was changed")
    }
    check("release line: a Firefox beta stays on the beta") {
        try expectEqual(await (try setup(["firefox": "163.0.1"])).checker.checkOne(firefox("163.0", betaINI)).result, .upToDate)
        let next = await (try setup(["firefox": "163.0.1", "firefox@beta": "164.0b1"])).checker.checkOne(firefox("163.0", betaINI))
        try expectEqual(offered(next), "164.0"); try expectEqual(next.source, .homebrewCask(token: "firefox@beta"))
    }
    check("release line: a copy of Firefox that can't be identified is offered nothing; the user's own source still counts") {
        for unknown in [nil, Data("[App]\nName=Firefox\n".utf8)] {
            let outcome = await (try setup()).checker.checkOne(firefox("153.8.0", unknown))
            try expectEqual(outcome.result, .noSource); try expectEqual(outcome.noSourceReason, .unknownTrack); try expect(!outcome.installable, "installable")
        }
        let own = try setup(catalogue: UserCatalogue(entries: ["org.mozilla.firefox": .source(.homebrewCask(token: "firefox"))]))
        try expectEqual(offered(await own.checker.checkOne(firefox("153.8.0", esrINI))), "162.0.2")
    }
    check("release line: ESR beats a Homebrew record or a curated entry for the regular cask") {
        let s = try setup(builtIn: ["org.mozilla.firefox": .homebrewCask(token: "firefox")], homebrew: record("firefox", "153.8.0", "Firefox.app"))
        try expectEqual(offered(await s.checker.checkOne(firefox("153.8.0", esrINI))), "153.9.0")
    }

    let curatedBlender: [String: UpdateSource] = ["org.blenderfoundation.blender": .homebrewCask(token: "blender")]
    func blender(_ version: String) -> InstalledApp { copy("Blender", "org.blenderfoundation.blender", version) }
    check("release line: Blender LTS gets LTS updates, and leaves the LTS only as an upgrade") {
        let s = try setup(builtIn: curatedBlender)
        let behind = await s.checker.checkOne(blender("5.2.3"))
        try expectEqual(offered(behind), "5.2.6"); try expectEqual(behind.majorUpgrade, nil); try expectEqual(behind.source, .homebrewCask(token: "blender@lts"))
        let current = await s.checker.checkOne(blender("5.2.6"))
        try expectEqual(offered(current), "5.3.1"); try expectEqual(current.majorUpgrade, .leavesTrack(.longTerm)); try expect(current.installable, "a click could not install it")
        try expectEqual(CheckReportRow(current).majorUpgrade, "major_upgrade_track")
        // Once Homebrew's LTS cask has moved on, 5.2 is still known as a long-term version.
        let later = await (try setup(["blender": "5.8.0", "blender@lts": "5.7.2"], builtIn: curatedBlender)).checker.checkOne(blender("5.2.9"))
        try expectEqual(later.majorUpgrade, .leavesTrack(.longTerm))
    }
    check("release line: regular Blender updates as before, and a Homebrew LTS copy follows its own cask") {
        let s = try setup(["blender": "5.4.0"], builtIn: curatedBlender)
        for version in ["5.3.1", "5.1.2"] {
            let outcome = await s.checker.checkOne(blender(version))
            try expectEqual(offered(outcome), "5.4.0"); try expectEqual(outcome.majorUpgrade, nil, version)
        }
        let brewed = try setup(builtIn: curatedBlender, homebrew: record("blender@lts", "5.2.6", "Blender.app"))
        let outcome = await brewed.checker.checkOne(blender("5.2.6"))
        try expectEqual(outcome.result, .upToDate); try expectEqual(outcome.source, .homebrewCask(token: "blender@lts"))
    }

    check("release line: test versions are recognised by their label, and normal versions are not") {
        for (version, label) in [("8.12.50-23.BETA", "beta"), ("3.2.0-RC3", "rc"), ("7.5b6", "b"), ("6.3.2fc2", "fc"), ("10.1beta07 (build 6650)", "beta"),
                                 ("2027.01.0-daily+138", "daily"), ("6.5.1 nightly (7310)", "nightly"), ("0.20.0-dev", "dev"), ("playtest-20261026", "playtest")] {
            try expectEqual(ReleaseTrack.label(in: version), label, version)
        }
        for version in ["1.0", "1.28b", "0.1.68a", "Build 4214", "7.2.5 (90525)", "0.4.32+3", "2026.1223.1-lazer", "26.198.1011", "4.0.1-53be01da", "1.2.device"] {
            try expectEqual(ReleaseTrack.label(in: version), nil, version)
        }
        try expect(ReleaseTrack.isTestCopy(copy("G", "g", "4ec11bdae")) && !ReleaseTrack.isTestCopy(copy("G", "g", "20250330")), "commit version")
        try expect(ReleaseTrack.isTestCopy(copy("M", "m", "6.64", build: "6.64b22")), "label in the build")
        try expect(ReleaseTrack.hasTestMarker(infoPlist: ["OMNIWMCanaryTag": "canary-1"]) && ReleaseTrack.hasTestMarker(infoPlist: ["CFBundleIconName": "AppIcon-zBeta"]), "markers missed")
        try expect(!ReleaseTrack.hasTestMarker(infoPlist: ["CFBundleIconName": "AppIcon", "CFBundleIconFile": "Alphabeta"]), "normal icon taken for a marker")
    }
    check("release line: a beta follows its own cask, and moves to the regular version only as an upgrade") {
        func password(_ version: String) -> InstalledApp { copy("1Password", "com.1password.1password", version) }
        let own = await (try setup()).checker.checkOne(password("8.12.50-23.BETA"))
        try expectEqual(offered(own), "8.12.51-3.BETA"); try expectEqual(own.majorUpgrade, nil); try expectEqual(own.source, .homebrewCask(token: "1password@beta"))
        let s = try setup(["1password": "8.12.52"])
        let left = await s.checker.checkOne(password("8.12.51-3.BETA"))
        try expectEqual(offered(left), "8.12.52"); try expectEqual(left.majorUpgrade, .leavesTrack(.test))
        // The nightly cask has no version to compare, so a nightly is only ever asked about.
        try expectEqual(await s.checker.checkOne(password("8.12.50-18.NIGHTLY")).majorUpgrade, .leavesTrack(.test))
        let regular = await s.checker.checkOne(password("8.12.50"))
        try expectEqual(offered(regular), "8.12.52"); try expectEqual(regular.majorUpgrade, nil)
    }
    check("release line: two 1Password betas of the same version are ordered by the number before the label") {
        func order(_ a: String, _ b: String) -> ComparisonResult { VersionComparator.compare(a, b) }
        try expectEqual(order("8.12.50-23.BETA", "8.12.50-18.BETA"), .orderedDescending)
        try expectEqual(order("8.12.50-9.BETA", "8.12.50-18.BETA"), .orderedAscending)
        try expectEqual(order("8.12.50-18.BETA", "8.12.50-18.beta"), .orderedSame)
        // Everything else with a leading number stays equal, as before.
        for (a, b) in [("8.12.50-23.BETA", "8.12.50-18.NIGHTLY"), ("8.12.50-23.BETA", "8.12.50"), ("1.0-2", "1.0-1"), ("1.0-2.3", "1.0-1.3"), ("1.0-2.abc", "1.0-1.abc")] {
            try expectEqual(order(a, b), .orderedSame, "\(a) \(b)")
        }
        let s = try setup(["1password@beta": "8.12.50-23.BETA"])
        let behind = await s.checker.checkOne(copy("1Password", "com.1password.1password", "8.12.50-18.BETA"))
        try expectEqual(offered(behind), "8.12.50-23.BETA"); try expectEqual(behind.majorUpgrade, nil)
        try expectEqual(behind.source, .homebrewCask(token: "1password@beta"))
        try expectEqual(await s.checker.checkOne(copy("1Password", "com.1password.1password", "8.12.50-23.BETA")).result, .upToDate)
    }
    check("release line: a test cask whose versions aren't labelled like the app's is not used") {
        let outcome = await (try setup()).checker.checkOne(copy("Snitch", "test.snitch", "6.5.1 nightly (7310)"))
        try expect(outcome.source != .homebrewCask(token: "snitch@nightly"), "would be refused after downloading")
        try expect(outcome.majorUpgrade != nil, "moved to the regular version unasked")
    }
    check("release line: apps without another line, older numbered casks and the app's own Sparkle feed are unchanged") {
        let s = try setup()
        let lonely = await s.checker.checkOne(copy("Lonely", "test.lonely", "2.0-beta.1"))
        try expectEqual(offered(lonely), "2.1"); try expectEqual(lonely.majorUpgrade, nil)
        try expectEqual(await s.checker.checkOne(copy("BBEdit", "com.barebones.bbedit", "16.0")).majorUpgrade, nil)
        try expectEqual(await s.checker.checkOne(copy("BBEdit", "com.barebones.bbedit", "14.6.9")).majorUpgrade, .newMajorVersion(from: "14.6.9", to: "16.1.1"))
    }
    check("release line: Sparkle's own minimum still decides, and a marked offer is never an ordinary update") {
        var offer = UpdateOffer(displayVersion: "1.5", buildVersion: "20", downloadURL: URL(string: "https://x.test/a.zip")!, format: .zip,
                                source: .sparkle(feed: feed), minimumAutoupdateVersion: "5")
        try expectEqual(MajorUpgradeRule.classify(installedShortVersion: "4ec11bdae", installedBuild: "10", offer: offer), nil)
        offer.markForTesting(.test)
        try expectEqual(MajorUpgradeRule.classify(installedShortVersion: "4ec11bdae", installedBuild: "10", offer: offer), .leavesTrack(.test))
    }
}
