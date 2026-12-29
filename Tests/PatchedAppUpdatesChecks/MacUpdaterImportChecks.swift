import Foundation
import SwiftUI
import UpdateSources
@_spi(Testing) import PatchedClient

// Import from MacUpdater: what is read from its two files, what is offered, and what is hidden. The files are made
// here in the format MacUpdater 3.5.0 uses. Fakes and temporary folders only.

private func library(preferences: Any?, found: Any?) throws -> URL {
    let tmp = realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
    let root = URL(fileURLWithPath: tmp + "/patched-macupdater-\(UUID().uuidString)")
    let files = MacUpdaterSettings.Files(library: root)
    for (value, file, format) in [(preferences, files.preferences, PropertyListSerialization.PropertyListFormat.binary), (found, files.foundApps, .xml)] {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let value { try PropertyListSerialization.data(fromPropertyList: value, format: format, options: 0).write(to: file) }
    }
    return root
}
private func none(_ app: InstalledApp, _ reason: NoSourceReason) -> AppCheckOutcome {
    AppCheckOutcome(app: app, teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: reason)
}
private func found(_ name: String, path: String? = nil, id: String? = nil) -> [String: Any] {
    ["p": path ?? "/Fake/\(name).app", "n": name, "bid": id ?? "com.example.\(name.lowercased())", "v": "1.0", "hu": 0]
}

@MainActor func registerMacUpdaterImportChecks() {
    check("MacUpdater files: permanent ignores and found apps are read; snoozes, odd entries and missing files are left out") {
        let root = try library(preferences: ["IgnoreApps": ["/Applications/Kept.app", "/Applications/Snoozed.app", "/Applications/Slash.app/", 7, "relative.app"] as [Any],
                                             "IgnoreAppsExpiryEntries": ["/Applications/Snoozed.app": Date(timeIntervalSince1970: 1_900_000_000)],
                                             "IgnoreAppsUI": [["appName": "/Applications/Other.app"]]] as [String: Any],
                               found: [found("Firefox", id: "org.mozilla.firefox|mozilla-release|162.0.2"), ["p": "/Applications/NoName.app"], ["n": "No path"], "text"] as [Any])
        defer { try? FileManager.default.removeItem(at: root) }
        let files = MacUpdaterSettings.Files(library: root)
        let settings = try MacUpdaterSettings.load(files)
        try expect(files.exist && settings.ignoredPaths == ["/Applications/Kept.app", "/Applications/Slash.app"], "ignored: \(settings.ignoredPaths)")
        try expect(settings.apps == [.init(path: "/Fake/Firefox.app", name: "Firefox", bundleID: "org.mozilla.firefox"),
                                     .init(path: "/Applications/NoName.app", name: "NoName", bundleID: nil)], "apps: \(settings.apps)")
        let empty = try library(preferences: nil, found: nil); defer { try? FileManager.default.removeItem(at: empty) }
        let nothing = MacUpdaterSettings.Files(library: empty)
        try expect(try !nothing.exist && MacUpdaterSettings.load(nothing) == MacUpdaterSettings(ignoredPaths: [], apps: []), "missing files")
        try Data("not a property list {".utf8).write(to: nothing.preferences)
        do { _ = try MacUpdaterSettings.load(nothing); throw CheckFailure(description: "a broken file was accepted") } catch is CheckFailure { throw CheckFailure(description: "a broken file was accepted") } catch {}
        try expect(MacUpdaterSettings.Files.standard() == nil, "the real Library is reachable from tests")
    }

    check("MacUpdater plan: what is hidden and what is listed as not covered") {
        let twin = InstalledApp(name: "Twin", path: "/Fake/Twin2.app", bundleID: "com.example.twin", shortVersion: "1.0", build: "1.0")
        let patched = InstalledApp(name: "Patched", path: "/Fake/Patched.app", bundleID: NoSourceReason.patchedBundleID, shortVersion: "0.6", build: "0.6")
        let controller = makeController(outcomes: [
            outcome(app("Wanted"), .updateAvailable(offer("2.0"))), outcome(app("Twin"), .upToDate), outcome(twin, .upToDate), none(app("Already"), .ignored),
            outcome(app("Mine"), .upToDate), none(patched, .thisApp), outcome(app("Fine"), .upToDate), none(app("NoFeed"), .noPublicFeed), none(app("Helper"), .updatedElsewhere),
            none(app("Store"), .appStoreNotListed), outcome(app("Guess"), .updateAvailable(offer("2.0")), low: true), outcome(app("Broken"), .refused(.network("HTTP 404"))),
            none(InstalledApp(name: "Moved", path: "/Fake/Sub/Moved.app", bundleID: "com.example.moved", shortVersion: "1", build: "1"), .updatedElsewhere)])
        await runCheck(controller)
        let settings = MacUpdaterSettings(
            ignoredPaths: ["/Fake/Wanted.app", "/Fake/Twin.app", "/Fake/Twin2.app", "/Fake/Already.app", "/Fake/Mine.app", "/Fake/Patched.app", "/Fake/Gone.app"],
            apps: ["Fine", "NoFeed", "Helper", "Store", "Guess", "Broken", "Moved", "Deleted", "Already"].map { .init(path: "/Fake/\($0).app", name: $0, bundleID: "com.example.\($0.lowercased())") }
                + [.init(path: "/Tools/Elsewhere.app", name: "Elsewhere", bundleID: "com.example.elsewhere"), .init(path: "/Tools/Elsewhere.app", name: "Elsewhere", bundleID: "com.example.elsewhere"),
                   .init(path: "/Applications/Xcode.app", name: "Xcode", bundleID: "com.apple.dt.Xcode"), .init(path: "/Applications/MacUpdater.app", name: "MacUpdater", bundleID: MacUpdaterSettings.bundleID)])
        let plan = MacUpdaterImportPlan(settings, rows: controller.rows, userSources: ["com.example.mine": .homebrewCask(token: "mine")]) { $0 != "/Fake/Deleted.app" }
        try expect(plan.toHide.map(\.name) == ["Twin", "Wanted"], "hide: \(plan.toHide)")
        try expect(plan.uncovered.map(\.name) == ["Broken", "Elsewhere", "Guess", "NoFeed"], "uncovered: \(plan.uncovered.map(\.name))")
        try expect(plan.uncovered.map(\.reason) == [.failing, .notFound, .unconfirmed, .noSource], "reasons: \(plan.uncovered.map(\.reason))")
    }

    check("MacUpdater import: offered once, reads on a click, hides only the ticked apps, and nothing before that") {
        let root = try library(preferences: ["IgnoreApps": ["/Fake/One.app", "/Fake/Two.app", "/Fake/Three.app"]], found: [found("Four")]); defer { try? FileManager.default.removeItem(at: root) }
        let list = ["One", "Two", "Three", "Four"].map { outcome(app($0), .updateAvailable(offer("2.0"))) }
        let world = World(list), edits = Recorder()
        let controller = makeController(outcomes: list, world: world, editCatalogue: { id, ignored in
            if id == "com.example.three" { throw CatalogueError(message: "no") }
            edits.note("\(id) \(ignored)")
        })
        let importer = MacUpdaterImportController(updates: controller, files: .init(library: root), exists: { _ in true })
        try expect(importer.showsOffer && !importer.canOpen, "openable before a check")
        await runCheck(controller)
        importer.open(in: .updates); await importer.waitUntilIdle()
        guard case .review(let plan)? = importer.stage else { throw CheckFailure(description: "stage \(String(describing: importer.stage))") }
        try expect(plan.toHide.map(\.name) == ["One", "Three", "Two"] && plan.uncovered.isEmpty && edits.events.isEmpty, "plan \(plan) edits \(edits.events)")
        importer.tick("/Fake/Two.app", false)
        importer.hideChosen(); await importer.waitUntilIdle()
        try expect(importer.stage == .hidden(1, failed: ["Three"]) && edits.events == ["com.example.one true"], "\(String(describing: importer.stage)) \(edits.events)")
        try expect(controller.rows.filter(\.isIgnored).map(\.name) == ["One"] && controller.updateAllCount == 3, "rows")
        importer.close()
        try expect(!importer.showsOffer && importer.isAvailable && importer.host == nil && importer.canOpen, "offered again")
        importer.dismissOffer(); importer.open(in: .settings); await importer.waitUntilIdle()
        try expect(importer.host == .settings, "Settings can't open it again")
    }

    check("MacUpdater import: never offered without MacUpdater, and unreadable files are reported") {
        let empty = try library(preferences: nil, found: nil); defer { try? FileManager.default.removeItem(at: empty) }
        let controller = makeController(outcomes: [outcome(app("One"), .upToDate)], editCatalogue: { _, _ in })
        await runCheck(controller)
        try expect(!MacUpdaterImportController(updates: controller, files: .init(library: empty)).showsOffer && !MacUpdaterImportController.system(updates: controller).isAvailable, "offered")
        try Data("{".utf8).write(to: MacUpdaterSettings.Files(library: empty).preferences)
        let importer = MacUpdaterImportController(updates: controller, files: .init(library: empty))
        importer.open(in: .updates); await importer.waitUntilIdle()
        try expect(importer.stage == .unreadable, "stage \(String(describing: importer.stage))")
    }

    check("offscreen: the MacUpdater offer and sheet paint") {
        let root = try library(preferences: ["IgnoreApps": ["/Fake/One.app", "/Fake/Two.app"]], found: [found("NoFeed"), found("Elsewhere", path: "/Tools/Elsewhere.app")]); defer { try? FileManager.default.removeItem(at: root) }
        let controller = makeController(outcomes: [outcome(app("One"), .upToDate), outcome(app("Two"), .upToDate), none(app("NoFeed"), .noPublicFeed)], editCatalogue: { _, _ in })
        await runCheck(controller)
        let importer = MacUpdaterImportController(updates: controller, files: .init(library: root), exists: { _ in true })
        let screen = try paintView(AppUpdatesView(controller: controller, macUpdaterImport: importer), width: 820, height: 420)
        importer.open(in: .updates); await importer.waitUntilIdle()
        let sheet = try paintView(MacUpdaterImportSheet(importer: importer), width: 480, height: 420)
        importer.hideChosen(); await importer.waitUntilIdle()
        let done = try paintView(MacUpdaterImportSheet(importer: importer), width: 480, height: 160)
        try expect(screen.count > 5_000 && sheet.count > 5_000 && done.count > 2_000, "blank")
        if let dir = ProcessInfo.processInfo.environment["PATCHED_SOURCE_PNG_DIR"] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            for (name, image) in [("macupdater-offer", screen), ("macupdater-sheet", sheet), ("macupdater-done", done)] {
                try image.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
            }
        }
    }
}
