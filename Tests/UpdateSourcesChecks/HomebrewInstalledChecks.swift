import Foundation
@_spi(Testing) import UpdateSources

// Which apps Homebrew installed, read from a made-up Caskroom in a temporary folder.

private struct Caskroom {
    let prefix: String
    init() throws {
        prefix = testTemporaryDirectory.appendingPathComponent("brew-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: prefix + "/Caskroom", withIntermediateDirectories: true)
    }
    func write(_ text: String, _ path: String) throws {
        let file = prefix + "/Caskroom/" + path
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: file))
    }
    func install(_ token: String, _ version: String, app: String? = nil, tap: String? = "homebrew/cask",
                 timestamp: String = "20260101000000.000", artifacts: String = "[]", flight: Bool = false) throws {
        try write("{}", "\(token)/.metadata/\(version)/\(timestamp)/Casks/\(token).json")
        if let tap {
            try write(#"{"source":{"tap":"\#(tap)","version":"\#(version)"},"uninstall_flight_blocks":\#(flight),"uninstall_artifacts":\#(artifacts)}"#,
                      "\(token)/.metadata/INSTALL_RECEIPT.json")
        }
        if let app {
            try FileManager.default.createDirectory(atPath: prefix + "/Caskroom/\(token)/\(version)", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: prefix + "/Caskroom/\(token)/\(version)/" + (app as NSString).lastPathComponent,
                                                       withDestinationPath: app)
        }
    }
    var inventory: HomebrewInventory { HomebrewInventory.read(prefixes: [prefix]) }
}

private func caskJSON(_ version: String) -> Data {
    Data(#"{"token":"special","version":"\#(version)","url":"https://example.test/a.zip","sha256":"no_check","depends_on":{}}"#.utf8)
}

func registerHomebrewInstalledChecks() {
    check("homebrew installed: an app is tied to its cask by the link Homebrew leaves, with the newest recorded version") {
        let room = try Caskroom()
        try room.install("example", "1.0", app: "/Applications/Example.app", timestamp: "20250101000000.000")
        try room.install("example", "2.0,20", app: "/Applications/Example.app", timestamp: "20260101000000.000")
        let record = room.inventory.record(forAppAt: "/Applications/Example.app")
        try expectEqual(record?.token, "example"); try expectEqual(record?.version, "2.0,20")
        try expect(record?.isFromMainTap == true && record?.commandName == "example", "tap: \(String(describing: record))")
        try expectEqual(room.inventory.record(forAppAt: "/Applications/Other.app"), nil)
    }
    check("homebrew installed: without a link, the receipt and app folder say where the app is") {
        let room = try Caskroom()
        try room.install("example", "1.0", artifacts: #"[{"app":["Example.app"]},{"app":["Sub/Two.app",{"target":"Renamed.app"}]}]"#)
        try room.write(#"{"default":{"appdir":"/Applications"},"env":{},"explicit":{"appdir":"/Users/Shared/Apps"}}"#, "example/.metadata/config.json")
        try expectEqual(room.inventory.records.first?.appPaths, ["/Users/Shared/Apps/Example.app", "/Users/Shared/Apps/Renamed.app"])
    }
    check("homebrew installed: an app's path is tidied by name only, so one under /private keeps it") {
        // The app has to exist: Foundation drops "/private" only when what is left is a real path.
        let room = try Caskroom(), apps = NSTemporaryDirectory() + "patched-brew-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: apps) }
        try FileManager.default.createDirectory(atPath: apps + "/Example.app", withIntermediateDirectories: true)
        guard let resolved = realpath(apps, nil) else { throw CheckFailure(description: "no realpath") }
        defer { free(resolved) }
        let folder = String(cString: resolved), app = folder + "/Example.app"
        try expect(app.hasPrefix("/private/"), "not under /private: \(app)")
        try room.install("example", "1.0", app: folder + "/./x/../Example.app")
        try expectEqual(room.inventory.records.first?.appPaths, [app])
    }
    check("homebrew installed: old-name links, unfinished installs, bad names and disputed apps are not evidence") {
        let room = try Caskroom()
        try room.install("example", "1.0", app: "/Applications/Example.app")
        try FileManager.default.createSymbolicLink(atPath: room.prefix + "/Caskroom/old-example", withDestinationPath: "example")
        try room.write("x", "empty/1.0/file")
        try room.install("-bad", "1.0", app: "/Applications/Bad.app")
        try expectEqual(room.inventory.records.map(\.token), ["example"])
        try room.install("rival", "3.0", app: "/Applications/Example.app")
        try expectEqual(room.inventory.records.count, 2)
        try expectEqual(room.inventory.record(forAppAt: "/Applications/Example.app"), nil, "disputed")
    }
    check("homebrew installed: what a cask does is listed, and anything unexpected is unknown") {
        let room = try Caskroom()
        try room.install("example", "1.0", artifacts: #"[{"uninstall":[{"quit":"a","launchctl":"b"}]},{"app":["Example.app"]}]"#, flight: true)
        try expectEqual(room.inventory.records.first?.uninstallKinds, ["uninstall:quit", "uninstall:launchctl", "app", "flight_block"])
        try expectEqual(HomebrewArtifacts.kinds(["x"]), ["unknown"])
        // `brew info` puts where the app goes beside it; that is not a step. Anything else called "target" is unknown.
        try expectEqual(HomebrewArtifacts.kinds([["app": ["Example.app"], "target": "/Applications/Example.app"]]), ["app"])
        try expectEqual(HomebrewArtifacts.kinds([["target": "/Applications/Example.app"]]), ["target"])
        try expectEqual(HomebrewArtifacts.kinds([["app": ["Example.app"], "target": ["x"]]]), ["app", "target"])
        try expectEqual(HomebrewArtifacts.kinds(nil), nil)
        try room.install("plain", "1.0", tap: nil)
        try expectEqual(room.inventory.records.last?.uninstallKinds, nil, "no receipt")
    }
    check("homebrew installed: nothing real is read under the test tripwire") {
        if RealStateTripwire.isActive { try expectEqual(HomebrewInventory.systemPrefixes, []) }
    }
    check("homebrew installed: the recorded cask is the source, ahead of a match by name") {
        let room = try Caskroom()
        try room.install("special", "1.0", app: "/Applications/Example.app")
        let index = Data(#"[{"token":"special","artifacts":[]},{"token":"example","artifacts":[{"app":["Example.app"]}]}]"#.utf8)
        func checker(_ prefix: String?) -> UpdateChecker {
            let list = FakeFetcher([CaskIndexProvider.url.absoluteString: .success(index)])
            let feeds = FakeFetcher([HomebrewResolver.apiBase + "special.json": .success(caskJSON("2.0")),
                                     HomebrewResolver.apiBase + "example.json": .success(caskJSON("9.0")), sparkleFeedURL: .failure(.http(500))])
            let folder = testTemporaryDirectory.appendingPathComponent("brewindex-\(UUID().uuidString)")
            var homebrew: (@Sendable () -> HomebrewInventory)?
            if let prefix { homebrew = { HomebrewInventory.read(prefixes: [prefix]) } }
            return UpdateChecker(fetcher: feeds, caskIndex: CaskIndexProvider(fetcher: list, cacheDirectory: folder), builtIn: [:], environment: arm,
                                 teamID: { _ in "TEAM123456" }, storeCountry: "gb",
                                 homebrew: homebrew)
        }
        let found = await checker(room.prefix).check([app()])[0]
        try expectEqual(found.source, .homebrewCask(token: "special")); try expectEqual(found.homebrewToken, "special")
        try expect(found.installable && !found.lowConfidence, "not installable")
        let without = await checker(nil).check([app()])[0]
        try expectEqual(without.source, .homebrewCask(token: "example")); try expectEqual(without.homebrewToken, nil)
        // The app's own feed still comes first, and an App Store copy is never Homebrew's.
        let own = await checker(room.prefix).check([app(sparkle: sparkleFeedURL)])[0]
        try expectEqual(own.source?.kind, "sparkle"); try expectEqual(own.homebrewToken, "special")
        let store = await checker(room.prefix).check([app(mas: true)])[0]
        try expectEqual(store.homebrewToken, nil)
        // A third-party tap's cask is named, but its updates are not in the public list.
        let tapped = try Caskroom()
        try tapped.install("special", "1.0", app: "/Applications/Example.app", tap: "someone/tools")
        let other = await checker(tapped.prefix).check([app()])[0]
        try expectEqual(other.homebrewToken, "special"); try expectEqual(other.source, .homebrewCask(token: "example"))
        try expectEqual(tapped.inventory.records.first?.commandName, "someone/tools/special")
    }
}
