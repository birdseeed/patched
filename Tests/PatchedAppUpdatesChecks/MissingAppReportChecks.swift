import Foundation
import UpdateSources
@_spi(Testing) import PatchedClient

// Report Missing App: which rows offer it, what the report holds (and never holds), and what a click opens and copies.
// Fakes only; nothing real is opened, copied or looked up.

private func noFeed(_ app: InstalledApp) -> AppCheckOutcome {
    AppCheckOutcome(app: app, teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource,
                    noSourceReason: .noPublicFeed)
}
private func homeApp(_ name: String) -> InstalledApp {
    InstalledApp(name: name, path: "/Users/someone/Applications/\(name).app", bundleID: "com.example.\(name.lowercased())",
                 shortVersion: "2.1", build: "210")
}
private final class Paths: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    func note(_ path: String) { lock.withLock { paths.append(path) } }
    var all: [String] { lock.withLock { paths } }
}
private func query(_ url: URL, _ name: String) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
}

@MainActor func registerMissingAppReportChecks() {
    check("missing-app report: offered for no-feed and unconfirmed rows only") {
        let store = storeApp("Pages"), patched = InstalledApp(name: "Patched", path: "/Fake/Patched.app", bundleID: NoSourceReason.patchedBundleID, shortVersion: "0.6", build: "0.6")
        let controller = makeController(outcomes: [
            noFeed(app("NoFeed")),
            outcome(app("Guess"), .updateAvailable(offer("2.0")), low: true),
            outcome(app("Plain"), .upToDate),
            outcome(app("Updatable"), .updateAvailable(offer("2.0"))),
            AppCheckOutcome(app: app("Hidden"), teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .ignored),
            AppCheckOutcome(app: store, teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .appStoreNotListed),
            AppCheckOutcome(app: patched, teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .thisApp),
        ])
        await runCheck(controller)
        let offered = controller.rows.filter(controller.offersMissingAppReport).map(\.name).sorted()
        try expect(offered == ["Guess", "NoFeed"], "offered: \(offered)")
    }

    check("missing-app report: the text carries the app's details and reasoning, never its full path") {
        let report = MissingAppReport.make(name: "Thing", path: "/Users/someone/Applications/Thing.app", bundleID: "com.example.thing",
                                           version: "2.1 (210)", status: "no update source found",
                                           trace: ["catalogue: no entry", "Sparkle: no SUFeedURL", "has ``` fence"],
                                           patchedVersion: "0.6.0", macOSVersion: "26.1.0")
        try expect(report.title == "Missing app: Thing (com.example.thing)", "title: \(report.title)")
        for part in ["Thing.app in ~/Applications", "com.example.thing", "2.1 (210)", "Patched 0.6.0 on macOS 26.1.0",
                     "Sparkle: no SUFeedURL", "no update source found", "has ''' fence"] {
            try expect(report.body.contains(part), "missing \(part):\n\(report.body)")
        }
        try expect(!report.clipboardText.contains("/Users/someone") && !report.clipboardText.contains("someone"), "path leaked:\n\(report.clipboardText)")
        let missing = MissingAppReport.make(name: "X", path: "/Applications/X.app", bundleID: nil, version: "1", status: "s",
                                            trace: nil, patchedVersion: nil, macOSVersion: "26")
        try expect(missing.title == "Missing app: X" && missing.body.contains("X.app in /Applications") && missing.body.contains("(not available"), "no trace:\n\(missing.body)")
        let long = MissingAppReport.make(name: "L", path: "/Applications/L.app", bundleID: "a.b", version: "1", status: "s",
                                         trace: Array(repeating: String(repeating: "x", count: 1000), count: 100), patchedVersion: "1", macOSVersion: "26")
        try expect(long.body.count < MissingAppReport.maxBodyLength + 100, "body not capped: \(long.body.count)")
        let url = long.issueURL(repository: URL(string: "https://github.com/birdseeed/patched")!)
        try expect((url?.absoluteString.count ?? .max) < 8000, "issue URL too long: \(url?.absoluteString.count ?? -1)")
    }

    check("missing-app report: a click explains the app, copies the report and opens a pre-filled issue") {
        let opener = RecordingOpener()
        let thing = homeApp("Thing")
        let controller = makeController(outcomes: [noFeed(thing), outcome(app("Plain"), .upToDate)])
        controller.urlOpener = opener
        var copied: [String] = []
        let explainedPaths = Paths()
        controller.copyToClipboard = { copied.append($0); return true }
        controller.explainApp = { path in explainedPaths.note(path); return ["Sparkle: no SUFeedURL", "result: no source"] }
        controller.reportPatchedVersion = "0.6.0"; controller.reportMacOSVersion = "26.1.0"
        await runCheck(controller)
        try expect(opener.nothingOpened && copied.isEmpty && explainedPaths.all.isEmpty, "a check reported something")
        controller.reportMissingApp(id: "/Fake/Plain.app"); await controller.waitUntilIdle()
        try expect(opener.nothingOpened && copied.isEmpty && explainedPaths.all.isEmpty, "an up-to-date app was reported")
        controller.reportMissingApp(id: thing.path); await controller.waitUntilIdle()
        try expect(explainedPaths.all == [thing.path], "explained: \(explainedPaths.all)")
        try expect(opener.urls.count == 1, "opened: \(opener.urls)")
        let url = opener.urls[0]
        try expect(url.absoluteString.hasPrefix("https://github.com/birdseeed/patched/issues/new?"), "url: \(url)")
        try expect(query(url, "template") == "missing-app.md", "template: \(url)")
        try expect(query(url, "title") == "Missing app: Thing (com.example.thing)", "title: \(String(describing: query(url, "title")))")
        let body = query(url, "body") ?? ""
        try expect(body.contains("Sparkle: no SUFeedURL") && body.contains("Patched 0.6.0 on macOS 26.1.0") && !body.contains("someone"), "body:\n\(body)")
        try expect(copied.count == 1 && copied[0].hasPrefix("Missing app: Thing") && copied[0].contains(body), "copied: \(copied)")
        try expect(controller.reportNotice?.contains("open in your browser") == true && controller.reportNotice?.contains("hello@patched.im") == true,
                   "notice: \(String(describing: controller.reportNotice))")
        controller.dismissReportNotice()
        try expect(controller.reportNotice == nil, "notice not dismissed")
    }

    check("missing-app report: when the browser can't open it, the copied report and email address are offered") {
        let opener = RecordingOpener(); opener.failURLs = true
        let controller = makeController(outcomes: [noFeed(app("Thing"))])
        controller.urlOpener = opener
        controller.copyToClipboard = { _ in true }
        controller.explainApp = { _ in throw CheckFailure(description: "catalogue unreadable") }
        await runCheck(controller)
        controller.reportMissingApp(id: "/Fake/Thing.app"); await controller.waitUntilIdle()
        try expect(controller.reportNotice == "A report for Thing is copied. Paste it into an email to hello@patched.im.", "notice: \(String(describing: controller.reportNotice))")
        let body = opener.urls.first.flatMap { query($0, "body") } ?? ""
        try expect(body.contains("(not available"), "a failed explain should say so:\n\(body)")
        opener.failURLs = false
        controller.copyToClipboard = { _ in false }
        controller.reportRepository = nil
        controller.reportMissingApp(id: "/Fake/Thing.app"); await controller.waitUntilIdle()
        try expect(controller.reportNotice?.hasPrefix("Couldn't open or copy") == true && opener.urls.count == 1, "notice: \(String(describing: controller.reportNotice)) \(opener.urls)")
    }
}
