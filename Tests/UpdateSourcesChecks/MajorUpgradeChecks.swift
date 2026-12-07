import Foundation
@_spi(Testing) import UpdateSources

/// Major upgrades: Sparkle's own markers and the first-number rule, with the apps from tester feedback as cases.
func registerMajorUpgradeChecks() {
    let download = URL(string: "https://x.test/App.zip")!
    let feed = URL(string: "https://updates.example.test/appcast.xml")!
    let arm = HostEnvironment(arch: .arm64, osVersion: "15.1")
    func offer(_ version: String, build: String? = nil, minimumAutoupdate: String? = nil, informational: Bool = false) -> UpdateOffer {
        UpdateOffer(displayVersion: version, buildVersion: build, downloadURL: download, format: .zip, source: .homebrewCask(token: "example"),
                    minimumAutoupdateVersion: minimumAutoupdate, informational: informational)
    }
    func classify(_ installed: String?, _ offered: String, build: String? = nil, minimumAutoupdate: String? = nil,
                  informational: Bool = false) -> MajorUpgrade? {
        MajorUpgradeRule.classify(installedShortVersion: installed, installedBuild: build,
                                  offer: offer(offered, minimumAutoupdate: minimumAutoupdate, informational: informational))
    }
    func appcast(_ itemExtras: String) -> Data {
        Data(("""
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
        <item><enclosure url="https://x.test/a.zip" sparkle:version="300" sparkle:shortVersionString="3.0"/>\(itemExtras)</item>
        </channel></rss>
        """).utf8)
    }

    check("major upgrade: a rise in the first number is an upgrade (Backdrop, MDRP, Squash, PowerPhotos, beaTunes, FileMaker)") {
        for (from, to) in [("2.10.7", "3.0.1"), ("13.3.5", "15.0"), ("3.3.0", "4.0.5"), ("2.7.8", "3.5.2"), ("5.2.36", "6.0.3"),
                           ("22.0.4", "26.1.1.54"), ("17.0.488", "18.0.64"), ("0.9", "1.0"), ("v1.4", "v2.0")] {
            try expectEqual(classify(from, to), .newMajorVersion(from: from, to: to), "\(from) to \(to)")
        }
    }
    check("major upgrade: year numbering counts (Remote Desktop Manager 2025 to 2026)") {
        try expectEqual(classify("2025.3.8.3", "2026.3.1"), .newMajorVersion(from: "2025.3.8.3", to: "2026.3.1"))
    }
    check("major upgrade: same first number, rapid release and build-style numbers are ordinary updates") {
        for (from, to) in [("4.44.65", "4.53.292"), ("27.0.2", "27.1.0"), ("26.003.22110", "26.003.22182"), ("7.50", "7.50.3"),
                           ("134.0", "135.0.1"), ("26225.1708.5124.9749", "26304.1206.5384.1209"), ("120.0.1", "121.0")] {
            try expectEqual(classify(from, to), nil, "\(from) to \(to)")
        }
        try expectEqual(classify(nil, "3.0"), nil, "no installed version: nothing to compare")
        try expectEqual(classify("Nightly", "2.0"), nil, "no leading number")
        try expectEqual(classify("3.0", "2.0"), nil, "lower first number")
    }
    check("major upgrade: Sparkle minimumAutoupdateVersion is final, both ways") {
        // Below the developer's minimum: an upgrade even though the first number is unchanged.
        try expectEqual(classify("3.1", "3.9", build: "310", minimumAutoupdate: "390"), .developerMarked(minimumAutoupdateVersion: "390"))
        // At or above it: an ordinary update even though the first number rises.
        try expectEqual(classify("3.9", "4.0", build: "390", minimumAutoupdate: "390"), nil)
        // No build: the short version is compared.
        try expectEqual(classify("3.1", "4.0", minimumAutoupdate: "4.0"), .developerMarked(minimumAutoupdateVersion: "4.0"))
    }
    check("major upgrade: an informational release is an upgrade") {
        try expectEqual(classify("3.1", "3.2", informational: true), .informational)
    }
    check("major upgrade: App Store apps are never classified; up-to-date outcomes have none") {
        let store = InstalledApp(name: "S", path: "/Applications/S.app", bundleID: "s", shortVersion: "1.0", build: "1", isAppStore: true)
        try expectEqual(AppCheckOutcome(app: store, teamID: nil, source: .appStore(trackID: 1), lowConfidence: false, installable: false,
                                        result: .updateAvailable(offer("2.0"))).majorUpgrade, nil)
        let plain = InstalledApp(name: "P", path: "/Applications/P.app", bundleID: "p", shortVersion: "1.0", build: "1")
        try expectEqual(AppCheckOutcome(app: plain, teamID: nil, source: nil, lowConfidence: false, installable: true,
                                        result: .upToDate).majorUpgrade, nil)
        try expectEqual(AppCheckOutcome(app: plain, teamID: nil, source: nil, lowConfidence: false, installable: true,
                                        result: .updateAvailable(offer("2.0"))).majorUpgrade, .newMajorVersion(from: "1.0", to: "2.0"))
    }
    check("Sparkle: minimumAutoupdateVersion is read from the feed (element form)") {
        let o = try sparkleOffer(SparkleResolver.parse(appcast("<sparkle:minimumAutoupdateVersion>250</sparkle:minimumAutoupdateVersion>"),
                                                       feed: feed, environment: arm, installedBuild: "200"))
        try expectEqual(o.minimumAutoupdateVersion, "250"); try expectEqual(o.informational, false)
        try expectEqual(MajorUpgradeRule.classify(installedShortVersion: "2.0", installedBuild: "200", offer: o),
                        .developerMarked(minimumAutoupdateVersion: "250"))
        try expectEqual(MajorUpgradeRule.classify(installedShortVersion: "2.9", installedBuild: "260", offer: o), nil)
    }
    check("Sparkle: informationalUpdate applies to all, or only below a belowVersion") {
        let all = try sparkleOffer(SparkleResolver.parse(appcast("<sparkle:informationalUpdate/>"), feed: feed, environment: arm, installedBuild: "200"))
        try expect(all.informational, "an empty informationalUpdate applies to every version")
        let marked = appcast("<sparkle:informationalUpdate><sparkle:belowVersion>250</sparkle:belowVersion></sparkle:informationalUpdate>")
        try expect(try sparkleOffer(SparkleResolver.parse(marked, feed: feed, environment: arm, installedBuild: "200")).informational, "200 < 250")
        try expect(!(try sparkleOffer(SparkleResolver.parse(marked, feed: feed, environment: arm, installedBuild: "260")).informational), "260 >= 250")
        // A belowVersion outside informationalUpdate is not read.
        let stray = appcast("<sparkle:belowVersion>250</sparkle:belowVersion>")
        try expect(!(try sparkleOffer(SparkleResolver.parse(stray, feed: feed, environment: arm, installedBuild: "200")).informational), "stray belowVersion")
    }
    check("JSON report: majorUpgrade key is always present") {
        let plain = InstalledApp(name: "P", path: "/Applications/P.app", bundleID: "p", shortVersion: "1.0", build: "1")
        let outcomes = [
            AppCheckOutcome(app: plain, teamID: nil, source: .homebrewCask(token: "p"), lowConfidence: false, installable: true,
                            result: .updateAvailable(offer("2.0"))),
            AppCheckOutcome(app: plain, teamID: nil, source: .homebrewCask(token: "p"), lowConfidence: false, installable: true,
                            result: .updateAvailable(offer("1.1"))),
        ]
        let json = try JSONSerialization.jsonObject(with: CheckReportRow.json(outcomes)) as! [[String: Any]]
        try expectEqual(json[0]["majorUpgrade"] as? String, "major_upgrade_version")
        try expect(json[1]["majorUpgrade"] is NSNull, "null expected for an ordinary update")
    }
}
