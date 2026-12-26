import Foundation
import UpdateSources
import UpdateInstaller

// Moving an app from the App Store to its developer's own version (AppStoreSwap.swift). No App Store, network or root:
// a "store copy" is a fixture with a receipt, and the helper is a fake that swaps folders.

/// As macOS sees them: an App Store copy fails the developer's own signature check, and only a copy with a receipt
/// passes the App Store one.
private struct StoreVerifier: CodeVerifying {
    var inner = FakeVerifier()
    private func hasReceipt(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path + "/Contents/_MASReceipt") }
    func verifySignature(ofBundleAt path: String, teamID: String) throws {
        if hasReceipt(path) { throw InstallRefusal.signatureInvalid("fake: signed by the App Store") }
        try inner.verifySignature(ofBundleAt: path, teamID: teamID)
    }
    func assessGatekeeper(ofBundleAt path: String) throws { try inner.assessGatekeeper(ofBundleAt: path) }
    func verifyAppStoreSignature(ofBundleAt path: String, bundleID: String, teamID: String) throws {
        guard hasReceipt(path), try BundleFacts.read(bundleAt: path).bundleID == bundleID else {
            throw InstallRefusal.signatureInvalid("fake: not the App Store's")
        }
        try inner.verifySignature(ofBundleAt: path, teamID: teamID)
    }
}

private struct FakeProbe: AppStoreSwapProbing {
    var old: SandboxFacts? = SandboxFacts(sandboxed: true, shared: ["g=A"])
    var new: SandboxFacts? = SandboxFacts(sandboxed: true, shared: ["g=A", "g=B"])
    var same = true
    func sandbox(ofBundleAt path: String) -> SandboxFacts? {
        FileManager.default.fileExists(atPath: path + "/Contents/_MASReceipt") ? old : new
    }
    func isSameApp(_ new: String, as old: String) -> Bool { same }
}

private struct FeedOf: HTTPFetching {
    let short: String, build: String
    func fetch(_ url: URL, maxBytes: Int) async throws -> Data {
        Data("""
            <?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
            <sparkle:version>\(build)</sparkle:version><sparkle:shortVersionString>\(short)</sparkle:shortVersionString>
            <enclosure url="https://example.test/v2.zip" type="application/zip"/></item></channel></rss>
            """.utf8)
    }
}

private func swap(_ data: AppStoreSwap.DataOutcome = .stays, id: String = bundleID, team: String = teamA) -> AppStoreSwap {
    AppStoreSwap(name: "Example", bundleID: id, teamID: team, appStoreID: 1, source: .sparkle(feed: URL(string: "https://example.test/feed.xml")!), data: data)
}

private func addReceipt(_ app: String) throws {
    try FileManager.default.createDirectory(atPath: app + "/Contents/_MASReceipt", withIntermediateDirectories: true)
    try Data("receipt".utf8).write(to: URL(fileURLWithPath: app + "/Contents/_MASReceipt/receipt"))
}

private func storeWorld(newShort: String = "2.0", newBuild: String = "200", newID: String = bundleID, newTeam: String = teamA) throws -> World {
    let w = try world(newShort: newShort, newBuild: newBuild, newID: newID, newTeam: newTeam)
    try addReceipt(w.target)
    return w
}

private func move(_ w: World, _ helper: FakeHelper, _ entry: AppStoreSwap = swap(), short: String = "2.0", build: String = "200",
                  probe: FakeProbe = FakeProbe(), verifier: StoreVerifier = StoreVerifier(), running: FakeRunningApps = FakeRunningApps(),
                  quit: Bool = false, crashAt: TransactionJournal.Phase? = nil) async throws -> InstallReport {
    try await storeInstaller(w, helper, verifier: verifier, running: running, crashAt: crashAt)
        .moveFromAppStore(entry, appAt: w.target, quitIfRunning: quit, fetcher: FeedOf(short: short, build: build),
                          environment: HostEnvironment(arch: .arm64, osVersion: "15.0"), probe: probe)
}

private func storeInstaller(_ w: World, _ helper: FakeHelper, verifier: StoreVerifier = StoreVerifier(),
                            running: FakeRunningApps = FakeRunningApps(), crashAt: TransactionJournal.Phase? = nil,
                            prompt: Bool = false) -> UpdateInstaller {
    UpdateInstaller(locations: w.box.locations, downloader: w.downloader, verifier: verifier, runningApps: running, uid: 4242,
                    teamIDReader: fakeTeamReader,
                    hooks: TransactionHooks(afterJournalWrite: { if $0 == crashAt { throw SimulatedCrash(phase: $0.rawValue) } }),
                    quitTimeout: 1, adminPath: helperPath(helper, session: FakeSession(), prompt: prompt))
}

private func isStoreCopy(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path + "/Contents/_MASReceipt") }

private func expectUntouched(_ w: World, _ helper: FakeHelper, line: Int = #line) throws {
    try expect(isStoreCopy(w.target), "the App Store copy is gone", line: line)
    try expect(helper.storeMoves.isEmpty, "reached the helper", line: line)
    try expectConsistent(w, new: false, line: line)
}

func registerAppStoreSwapChecks() {
    check("app store move: the list has no duplicates, usable IDs, and only https sources") {
        let all = AppStoreSwaps.all
        try expect(!all.isEmpty, "empty list")
        try expectEqual(Set(all.map(\.bundleID)).count, all.count, "duplicate bundle ID")
        try expectEqual(Set(all.map(\.appStoreID)).count, all.count, "duplicate App Store ID")
        for entry in all {
            _ = try AppStoreSignature.requirement(bundleID: entry.bundleID)
            try expect(TeamIdentifier.isValid(entry.teamID) && entry.appStoreID > 0, entry.name)
            if case .sparkle(let feed) = entry.source { try expect(feed.scheme == "https", entry.name) }
        }
    }
    check("app store move: the store copy is replaced through the helper's own call, and kept as a backup that Roll back never uses") {
        let w = try storeWorld()
        let helper = FakeHelper()
        let report = try await move(w, helper)
        try expectEqual(report.status, .movedFromAppStore)
        try expectEqual(helper.storeMoves.count, 1)
        try expect(helper.replacements.isEmpty, "used another helper call")
        try expect(!isStoreCopy(w.target), "still the App Store copy")
        try expectEqual(try version(w.target), "2.0")
        try expectClean(w.box)
        let backup = try storeInstaller(w, helper).newestBackup(bundleID: bundleID).unwrapChecked()
        try expect(isStoreCopy(try backup.bundlePath.unwrapChecked()) && backup.isAppStoreCopy, "\(backup)")
        // The helper never steps back, and macOS's own prompt, where it is switched on, is refused this backup.
        try await expectRefusal("needs_admin") { _ = try await storeInstaller(w, helper).rollback(appAt: w.target) }
        try await expectRefusal("app_store_managed") { _ = try await storeInstaller(w, helper, prompt: true).rollback(appAt: w.target) }
    }
    check("app store move: the same version is fine, whatever its build number; an older one is refused before any download") {
        let same = try storeWorld(newShort: "1.0", newBuild: "7"), helper = FakeHelper()
        _ = try await move(same, helper, short: "1.0", build: "7")
        try expect(!isStoreCopy(same.target), "same version not moved")
        let older = try storeWorld(newShort: "0.9", newBuild: "900"), other = FakeHelper()
        try await expectRefusal("app_store_swap_older") { _ = try await move(older, other, short: "0.9", build: "900") }
        try expectEqual(older.downloader.calls, 0)
        try expectUntouched(older, other)
    }
    check("app store move: helper off, an ordinary copy, or an app the entry does not describe changes nothing") {
        let off = FakeHelper(); off.active = false
        let w = try storeWorld()
        try await expectRefusal("admin_replace_unavailable") { _ = try await move(w, off) }
        try expectUntouched(w, off)
        let helper = FakeHelper()
        for entry in [swap(id: "com.example.other"), swap(team: teamB)] {
            try await expectRefusal("app_store_swap_not_offered") { _ = try await move(w, helper, entry) }
        }
        try expectUntouched(w, helper)
        let ordinary = try world()
        try await expectRefusal("app_store_swap_not_offered") { _ = try await move(ordinary, helper) }
        try expect(helper.storeMoves.isEmpty, "moved an ordinary copy")
    }
    check("app store move: a download from another developer, with another bundle ID, or not notarised changes nothing") {
        let helper = FakeHelper()
        let team = try storeWorld(newTeam: teamB)
        try await expectRefusal("signature_invalid") { _ = try await move(team, helper) }
        try expectUntouched(team, helper)
        let id = try storeWorld(newID: "test.mac-updater.Other")
        do { _ = try await move(id, helper); throw CheckFailure(description: "accepted another app") } catch is InstallRefusal {}
        try expectUntouched(id, helper)
        let w = try storeWorld()
        try makeApp(at: w.box.fixtures + "/raw/Example.app", short: "2.0", build: "200", notarised: false)
        try FileManager.default.removeItem(atPath: w.archive)
        try zip(w.box.fixtures + "/raw/Example.app", to: w.archive)
        try await expectRefusal("notarisation_rejected") { _ = try await move(w, helper) }
        try expectUntouched(w, helper)
    }
    check("app store move: data that is said to stay must be reachable by the new copy, or nothing changes") {
        let helper = FakeHelper()
        let bad: [FakeProbe] = [FakeProbe(new: SandboxFacts(sandboxed: false, shared: ["g=A"])),
                                FakeProbe(new: SandboxFacts(sandboxed: true)), FakeProbe(same: false), FakeProbe(new: nil), FakeProbe(old: nil)]
        for probe in bad {
            let w = try storeWorld()
            try await expectRefusal("app_store_swap_data") { _ = try await move(w, helper, probe: probe) }
            try expectUntouched(w, helper)
        }
        // An app that is said to start fresh is allowed to.
        let fresh = try storeWorld()
        _ = try await move(fresh, helper, swap(.signInAgain), probe: bad[0])
        try expect(!isStoreCopy(fresh.target), "not moved")
    }
    check("app store move: an open app is only quit when the person said so") {
        let w = try storeWorld(), helper = FakeHelper(), running = FakeRunningApps()
        running.set(running: w.target, willQuit: true)
        try await expectRefusal("app_running") { _ = try await move(w, helper, running: running) }
        try expectEqual(running.quitRequests, 0)
        try expectUntouched(w, helper)
        _ = try await move(w, helper, running: running, quit: true)
        try expectEqual(running.relaunched, [w.target])
    }
    check("app store move: a new copy that fails its check once installed is replaced by the exact App Store copy") {
        let w = try storeWorld(), helper = FakeHelper()
        helper.onStoreMove = { try tamper($0) }
        try await expectRefusal("verification_failed_after_swap") { _ = try await move(w, helper) }
        try expect(isStoreCopy(w.target), "the App Store copy was not put back")
        try expectEqual(helper.storeRestores.count, 1)
        try expectEqual(try version(w.target), "1.0")
        try expectClean(w.box)
    }
    check("app store move: a helper refusal leaves the App Store copy and no backup") {
        let w = try storeWorld(), helper = FakeHelper()
        helper.failStoreMove = .appStoreSwap(.notOffered, "not on the list")
        try await expectRefusal("app_store_swap_not_offered") { _ = try await move(w, helper) }
        try expect(isStoreCopy(w.target), "gone")
        try expectConsistent(w, new: false)
    }
    check("app store move: a crash before or after the swap is settled by recover, even when the version is the same") {
        for phase in [TransactionJournal.Phase.prepared, .swapped] {
            let w = try storeWorld(newShort: "1.0", newBuild: "100"), helper = FakeHelper()
            do { _ = try await move(w, helper, short: "1.0", build: "100", crashAt: phase); throw CheckFailure(description: "no crash") }
            catch is SimulatedCrash {}
            let result = await storeInstaller(w, helper).recover()
            guard case .success(let outcome)? = result.reports.first?.result else { throw CheckFailure(description: "\(phase): \(result)") }
            try expectEqual(outcome, phase == .swapped ? .completed : .reverted, "\(phase)")
            try expectEqual(isStoreCopy(w.target), phase == .prepared, "\(phase)")
            try expectClean(w.box)
        }
    }
    check("app store move: the helper goes by its own list and the installed app, never the caller") {
        let list = [swap()]
        try expectEqual(try HelperPolicy.checkAppStoreSwap(bundleID: bundleID, teamID: teamA, in: list), list[0])
        for (id, team) in [("com.example.other", teamA as String?), (bundleID, teamB), (bundleID, nil)] {
            do { _ = try HelperPolicy.checkAppStoreSwap(bundleID: id, teamID: team, in: list); throw CheckFailure(description: "accepted \(id)") }
            catch let refusal as InstallRefusal { try expectEqual(refusal.code, "app_store_swap_not_offered") }
        }
        do { _ = try AppStoreSignature.requirement(bundleID: "x\" or anchor apple"); throw CheckFailure(description: "injected") }
        catch is InstallRefusal {}
    }
    check("app store move: entitlements are read by kind, and one group never stands in for another") {
        let facts = SandboxFacts(entitlements: ["com.apple.security.app-sandbox": true,
                                                "com.apple.security.application-groups": ["T.a"], "keychain-access-groups": ["T.a"],
                                                "com.apple.developer.ubiquity-kvstore-identifier": "T.kv"])
        try expect(facts.sandboxed, "sandbox")
        try expectEqual(facts.shared, ["com.apple.security.application-groups=T.a", "keychain-access-groups=T.a",
                                       "com.apple.developer.ubiquity-kvstore-identifier=T.kv"])
        try expect(!SandboxFacts(entitlements: [:]).sandboxed, "sandboxed without saying so")
    }
}
