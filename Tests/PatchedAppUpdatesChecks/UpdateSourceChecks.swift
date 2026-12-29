import Foundation
import SwiftUI
import UpdateSources
@_spi(Testing) import PatchedClient

// Add Update Source: which rows offer it, what is looked up before saving, and what ends up in catalogue.json.
// Fakes and temporary folders only.

private struct NoCasks: CaskIndexProviding { func index() async -> Result<CaskIndex, RefusalReason> { .failure(.network("test")) } }
private final class FeedFetcher: HTTPFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String: String]
    init(_ bodies: [String: String]) { self.bodies = bodies }
    func fetch(_ url: URL, maxBytes: Int) async throws -> Data {
        guard let body = lock.withLock({ bodies[url.absoluteString] }) else { throw FetchError.http(404) }
        return Data(body.utf8)
    }
}
private func noFeed(_ app: InstalledApp) -> AppCheckOutcome {
    AppCheckOutcome(app: app, teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .noPublicFeed)
}
private func feed(_ version: String) -> String {
    """
    <?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
    <item><sparkle:version>\(version)</sparkle:version><enclosure url="https://example.com/app-\(version).zip" length="10" type="application/octet-stream"/></item></channel></rss>
    """
}

@MainActor func registerUpdateSourceChecks() {
    check("update source: offered where Patched found nothing usable, and for an app that already has the user's source") {
        let store = storeApp("Pages"), patched = InstalledApp(name: "Patched", path: "/Fake/Patched.app", bundleID: NoSourceReason.patchedBundleID, shortVersion: "0.6", build: "0.6")
        let controller = makeController(outcomes: [
            noFeed(app("NoFeed")), outcome(app("Guess"), .updateAvailable(offer("2.0")), low: true), outcome(app("Broken"), .refused(.network("HTTP 404"))),
            outcome(app("Plain"), .upToDate), outcome(app("Mine"), .upToDate),
            noFeed(InstalledApp(name: "NoID", path: "/Fake/NoID.app", bundleID: nil, shortVersion: "1", build: "1")),
            AppCheckOutcome(app: app("Hidden"), teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .ignored),
            AppCheckOutcome(app: store, teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .appStoreNotListed),
            AppCheckOutcome(app: patched, teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .thisApp),
        ])
        await runCheck(controller)
        try expect(!controller.rows.contains(where: controller.offersSourceEdit), "offered without a way to save")
        controller.sourceEditing = UpdateSourceEditing(read: { ["com.example.mine": .homebrewCask(token: "mine")] }, trial: { _, _ in nil }, edit: { _, _ in })
        await runCheck(controller)
        let offered = controller.rows.filter(controller.offersSourceEdit).map(\.name)
        try expect(offered == ["Broken", "Guess", "Mine", "NoFeed"], "offered: \(offered)")
        try expect(controller.rows.filter(controller.hasUserSource).map(\.name) == ["Mine"], "user's own")
    }

    check("update source: a source that doesn't answer is explained and never saved; closing the sheet saves nothing") {
        let saved = Recorder(), noted = app("NoFeed")
        let controller = makeController(outcomes: [noFeed(noted)])
        controller.sourceEditing = UpdateSourceEditing(read: { [:] }, trial: { _, source in
            outcome(noted, source.kind == "github" ? .upToDate : .refused(.network(source.locator.hasSuffix("b.xml") ? "HTTP 500" : "HTTP 404")), source: source)
        }, edit: { id, source in saved.note("\(id) \(source?.locator ?? "none")") })
        await runCheck(controller)
        controller.editSource(id: noted.path)
        try expect(controller.sourceSheet?.name == "NoFeed" && controller.sourceSheet?.current == nil, "sheet: \(String(describing: controller.sourceSheet))")
        controller.saveSource("http://example.com/a.xml")
        try expect(controller.sourceSheet?.problem?.contains("https") == true && !controller.isWorking, "http accepted")
        controller.saveSource("https://example.com/a.xml"); await controller.waitUntilIdle()
        try expect(controller.sourceSheet?.problem == "Nothing was found at that address." && controller.sourceSheet?.isBusy == false, "problem: \(String(describing: controller.sourceSheet?.problem))")
        controller.saveSource("https://example.com/b.xml"); await controller.waitUntilIdle()
        try expect(controller.sourceSheet?.problem == "That didn't work: network error: HTTP 500", "problem: \(String(describing: controller.sourceSheet?.problem))")
        controller.saveSource("owner/name"); controller.cancelSourceEdit(); await controller.waitUntilIdle()
        try expect(saved.events.isEmpty && controller.sourceSheet == nil, "saved after closing: \(saved.events)")
        controller.editSource(id: noted.path); controller.saveSource("owner/name"); await controller.waitUntilIdle()
        try expect(saved.events == ["com.example.nofeed owner/name"] && controller.sourceSheet == nil, "saved: \(saved.events)")
        controller.editSource(id: noted.path); controller.removeSource(); await controller.waitUntilIdle()
        try expect(saved.events.count == 1, "removed a source that isn't there")
    }

    check("update source: a failed save keeps the sheet open and says why") {
        let noted = app("NoFeed")
        let controller = makeController(outcomes: [noFeed(noted)])
        controller.sourceEditing = UpdateSourceEditing(read: { [:] }, trial: { _, source in outcome(noted, .upToDate, source: source) },
                                                       edit: { _, _ in throw CatalogueError(message: "disk full") })
        await runCheck(controller)
        controller.editSource(id: noted.path); controller.saveSource("owner/name"); await controller.waitUntilIdle()
        try expect(controller.sourceSheet?.problem == "Couldn't save the update source: disk full" && controller.sourceSheet?.isBusy == false, "\(String(describing: controller.sourceSheet))")
    }

    check("update source through the real wiring: looked up, saved, used, then removed") {
        let tmp = realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        let root = tmp + "/patched-source-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let contents = root + "/Apps/Tool.app/Contents"
        try FileManager.default.createDirectory(atPath: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.tool", "CFBundleName": "Tool", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1.0"],
                                           format: .xml, options: 0).write(to: URL(fileURLWithPath: contents + "/Info.plist"))
        let catalogue = URL(fileURLWithPath: root + "/catalogue.json")
        let controller = AppUpdatesController.live(catalogueURL: catalogue, applicationsRoot: root + "/Apps",
                                                   fetcher: FeedFetcher(["https://example.com/appcast.xml": feed("1.5"), "https://example.com/page": "<html></html>"]),
                                                   caskIndex: NoCasks(), installerLocations: .under(root + "/state"))
        await runCheck(controller)
        let id = try controller.rows.first.unwrap().id
        controller.editSource(id: id)
        controller.saveSource("https://example.com/page"); await controller.waitUntilIdle()
        try expect(controller.sourceSheet?.problem != nil && !FileManager.default.fileExists(atPath: catalogue.path), "a web page was saved as a feed")
        controller.saveSource("example.com/appcast.xml"); await controller.waitUntilIdle()
        let wanted = UpdateSource.sparkle(feed: URL(string: "https://example.com/appcast.xml")!)
        try expect(controller.sourceSheet == nil && controller.userSources == ["com.example.tool": wanted], "sheet \(String(describing: controller.sourceSheet)) sources \(controller.userSources)")
        try expect(try UserCatalogue.load(from: catalogue).entries == ["com.example.tool": .source(wanted)], "catalogue")
        let row = try controller.row(id: id).unwrap()
        try expect(row.latestVersion == "1.5" && row.source == "sparkle" && controller.hasUserSource(row), "row: \(row.latestVersion ?? "-") \(row.source)")
        controller.editSource(id: id)
        try expect(controller.sourceSheet?.current == wanted, "current source not shown")
        controller.removeSource(); await controller.waitUntilIdle()
        try expect(try UserCatalogue.load(from: catalogue).entries.isEmpty && controller.row(id: id)?.status == .noSource, "not removed")
    }

    check("offscreen: the update source sheet paints, with and without a source to remove") {
        let noted = app("NoFeed")
        let controller = makeController(outcomes: [noFeed(noted)])
        controller.sourceEditing = UpdateSourceEditing(read: { ["com.example.nofeed": .sparkle(feed: URL(string: "https://example.com/appcast.xml")!)] },
                                                       trial: { _, _ in nil }, edit: { _, _ in })
        await runCheck(controller)
        controller.editSource(id: noted.path)
        let image = try paintView(UpdateSourceSheetView(controller: controller), width: 460, height: 260)
        try expect(image.count > 3_000, "blank")
        if let dir = ProcessInfo.processInfo.environment["PATCHED_SOURCE_PNG_DIR"] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try image.write(to: URL(fileURLWithPath: dir + "/source-sheet.png"))
        }
    }
}
