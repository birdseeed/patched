import Foundation
import UpdateSources
import UpdateInstaller

// An organisation's per-app policies: reading them strictly, failing towards holding, and the installer's own refusal.

private struct PolicyManaged: ManagedPreferenceReading {
    var forced: [String: Any] = [:]
    func isForced(_ key: String) -> Bool { forced[key] != nil }
    func forcedValue(forKey key: String) -> Any? { forced[key] }
}
private func policies(_ value: Any) -> AppPolicies {
    AppPolicies.load(from: ManagedPreferences(reader: PolicyManaged(forced: [AppPolicies.preferenceKey: value])))
}
private var hold: [String: Any] { ["BundleID": bundleID, "Action": "hold"] }
private func pin(_ version: Any) -> [String: Any] { ["BundleID": bundleID, "Action": "pin", "MaxVersion": version] }

func registerAppPolicyChecks() {
    check("app policies: nothing managed means nothing held") {
        try expectEqual(AppPolicies.load(from: ManagedPreferences(reader: PolicyManaged())), .none)
        try expect(AppPolicies.none.hold(bundleID: bundleID, version: "2.0") == nil, "held with no policy")
    }
    check("app policies: a hold stops every version, for that app only, whatever the letter case") {
        let found = policies([hold.merging(["Reason": "Licence ends in May"]) { $1 }])
        try expect(found.problems.isEmpty && found.isManaged && !found.unreadable, "problems: \(found.problems)")
        try expectEqual(found.hold(bundleID: bundleID.uppercased(), version: "1.0.1")?.reason, "Licence ends in May")
        try expect(found.hold(bundleID: "com.example.other", version: "9") == nil, "held another app")
        try expect(found.hold(bundleID: nil, version: "9") == nil, "held an app with no bundle ID")
    }
    check("app policies: a pin allows versions up to its own numbers and stops the next") {
        let cases: [(String, String, Bool)] = [
            ("15", "15", true), ("15", "15.9.3", true), ("15", "14.99", true), ("15", "16.0", false), ("15", "150", false),
            ("15.2", "15.2.7", true), ("15.2", "15.3", false), ("15.2", "15", true), ("15.2", "15.10", false),
            ("15", "v15.1", true), ("15", "15-beta", true), ("15", "Fifteen", false), ("15", "", false), ("0", "0.9", true),
        ]
        for (limit, version, allowed) in cases {
            let held = policies([pin(limit)]).hold(bundleID: bundleID, version: version)
            try expect((held == nil) == allowed, "pin \(limit), version \(version): \(held == nil ? "allowed" : "stopped")")
        }
    }
    check("app policies: an entry with a readable bundle ID and anything else wrong holds that app and says why") {
        let bad: [(String, [String: Any])] = [
            ("no action", ["BundleID": bundleID]), ("unknown action", ["BundleID": bundleID, "Action": "ignore"]),
            ("pin without a version", ["BundleID": bundleID, "Action": "pin"]), ("version as a number", pin(15)),
            ("version with letters", pin("15.x")), ("version ending in a dot", pin("15.")),
            ("hold with a version", hold.merging(["MaxVersion": "3"]) { $1 }), ("misspelt key", hold.merging(["Maxversion": "3"]) { $1 }),
            ("reason on two lines", pin("15").merging(["Reason": "a\nb"]) { $1 }),
        ]
        for (label, entry) in bad {
            let found = policies([entry])
            try expect(found.hold(bundleID: bundleID, version: "1.0") != nil, "\(label): not held")
            try expect(found.problems.count == 1 && found.problems[0].contains(bundleID), "\(label): \(found.problems)")
        }
        let unusable = policies(["text", ["BundleID": "../evil", "Action": "hold"], hold])
        try expect(unusable.policies.count == 1 && unusable.problems.count == 2 && !unusable.unreadable, "mixed: \(unusable)")
    }
    check("app policies: an optional field a form left blank counts as absent") {
        let found = policies([pin("15").merging(["Reason": ""]) { $1 }, hold.merging(["MaxVersion": "", "BundleID": "com.example.other"]) { $1 }])
        try expect(found.problems.isEmpty && found.policies.count == 2, "problems: \(found.problems)")
        try expect(found.hold(bundleID: bundleID, version: "15.1") == nil, "a pin became a hold")
    }
    check("app policies: a value that is not an array, or too long, is unreadable") {
        for bad in ["hold", 3, true, hold, Array(repeating: hold, count: AppPolicyLimits.maxEntries + 1)] as [Any] {
            let found = policies(bad)
            try expect(found.unreadable && found.isManaged && found.problems.count == 1, "accepted \(type(of: bad))")
        }
        try expect(!policies([Any]()).unreadable, "an empty list is unreadable")
    }
    check("app policies: the installer refuses a held update before downloading, and installs an allowed one") {
        let w = try world()
        let app = InstalledApp(name: "Example", path: w.target, bundleID: bundleID, shortVersion: "1.0", build: "100")
        let o = offer("https://example.test/v2.zip")
        let outcome = AppCheckOutcome(app: app, teamID: teamA, source: o.source, lowConfidence: false, installable: true, result: .updateAvailable(o))
        for stopped in [policies([hold]), policies([pin("1")])] {
            try await expectRefusal("held_by_organisation") {
                _ = try await installer(w.box, downloader: w.downloader, policies: stopped).update(outcome)
            }
        }
        try expectEqual(w.downloader.calls, 0, "downloaded a held update")
        try expectEqual(try version(w.target), "1.0")
        try expectEqual(try await installer(w.box, downloader: w.downloader, policies: policies([pin("2")])).update(outcome).status, .installed)
    }
    check("app policies: a developer package newer than the offer is refused when the pin stops it, and allowed below it") {
        // The check offered 2.0, which the pin allows, but the unversioned URL serves 3.0.
        let stopped = AppPolicies(policies: [AppPolicy(bundleID: chromeID, maxVersion: [2])])
        let w = try chromeWorld(), opener = FakeOpener()
        try await expectRefusal("held_by_organisation") {
            _ = try await adminInstaller(w.box, admin: vendorAdminPath(w, distribution: distributionXML(version: "3.0"), opener: opener),
                                         downloader: w.downloader, policies: stopped).update(chromeOutcome(w), admin: AdminInteraction())
        }
        try expect(opener.opened.isEmpty, "Installer was opened: \(opener.opened)")
        try expectEqual(try version(w.target), "1.0")
        try expectClean(w.box)
        let x = try chromeWorld(), xOpener = FakeOpener(), target = x.target
        xOpener.onOpen = { _ in try installChrome(target, short: "2.1", build: "210") }
        let report = try await adminInstaller(x.box, admin: vendorAdminPath(x, distribution: distributionXML(version: "2.1"), opener: xOpener),
                                              downloader: x.downloader, policies: stopped).update(chromeOutcome(x), admin: AdminInteraction())
        try expect(report.status == .installed, "\(report)")
    }
    check("app policies: an ordinary installer package is judged by the app version inside it, before Installer opens") {
        let pinned = AppPolicies(policies: [AppPolicy(bundleID: bundleID, maxVersion: [2])])
        // label, the app's version in the Distribution, the package's own version, the listing has a hash, refused
        let cases: [(String, String?, String, Bool, Bool)] = [
            ("newer app inside", "3.0", "2.0", false, true), ("newer app inside, with a hash", "3.0", "2.0", true, true),
            ("allowed app inside a package labelled 99", "2.0", "99.0", false, false),
            ("no app version, no hash", nil, "2.0", false, true), ("no app version, with a hash", nil, "99.0", true, false),
        ]
        for (label, inside, own, hashed, refused) in cases {
            let w = try packageWorld(), opener = FakeOpener(), target = w.target
            opener.onOpen = { _ in try installByInstaller(target) }
            let xml = distributionXML(id: bundleID, version: own, bundle: inside)
            let subject = adminInstaller(w.box, admin: adminPath(opener: opener, distributions: fakeDistributions(xml)), downloader: w.downloader,
                                         uid: geteuid(), policies: pinned)
            let o = offer(v2pkg, format: .pkg, sha256: hashed ? try sha256Hex(w.archive) : nil)
            if refused {
                try await expectRefusal("held_by_organisation") {
                    _ = try await subject.update(appAt: w.target, offer: o, installable: true, admin: AdminInteraction())
                }
                try expect(opener.opened.isEmpty, "\(label): Installer was opened")
                try expectClean(w.box)
            } else {
                let report = try await subject.update(appAt: w.target, offer: o, installable: true, admin: AdminInteraction())
                try expect(report.status == .installed, "\(label): \(report)")
            }
        }
    }
    check("patched status: prints the policies and refuses extra arguments; --json needs a report") {
        let run = try runPatchedCLI(["status"])
        try expect(run.status == 0 && run.output.contains("App policies: none set") && run.output.contains("Status report: off"), "status: \(run)")
        let box = try Sandbox()
        try expectEqual(try runPatchedCLI(["status", "--json", "--state-root", box.root]).status, 1)
        try expectEqual(try runPatchedCLI(["status", "extra"]).status, 2)
    }
}
