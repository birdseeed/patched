import Foundation
import SwiftUI
import Vision
import UpdateSources
import UpdateInstaller
import PatchedShell
@_spi(Testing) import PatchedClient

// The Applications list: a read-only view of the Updates controller's rows. Fakes only; nothing here
// reveals a real file or opens a real app.

@MainActor final class FakeRevealer: FileRevealing {
    var paths: [String] = []
    func reveal(path: String) { paths.append(path) }
}

private func noSourceOutcome(_ name: String, _ reason: NoSourceReason, id: String? = nil) -> AppCheckOutcome {
    AppCheckOutcome(app: app(name, id: id), teamID: nil, source: nil, lowConfidence: false, installable: false,
                    result: .noSource, noSourceReason: reason)
}

/// One app of every kind, in unsorted order.
@MainActor private func mixedController(installer: FakeInstaller = FakeInstaller()) async -> AppUpdatesController {
    let cask = UpdateSource.homebrewCask(token: "low")
    let electron = UpdateSource.electron(feed: URL(string: "https://example.com/latest-mac.yml")!)
    let controller = makeController(outcomes: [
        outcome(app("Zulu"), .upToDate),
        outcome(app("Bravo", id: "com.vendor.Special"), .updateAvailable(offer("2.0"))),
        outcome(app("Alpha"), .upToDate, source: electron),
        outcome(app("Brew"), .updateAvailable(offer("3.0", source: cask)), source: cask, low: true),
        storeOutcome(app("Store"), version: "5.0"),
        noSourceOutcome("Feedless", .noPublicFeed), noSourceOutcome("Unlisted", .appStoreNotListed),
        noSourceOutcome("Patched", .thisApp, id: NoSourceReason.patchedBundleID)], installer: installer)
    await runCheck(controller)
    return controller
}

@MainActor func registerAppsListChecks() {
    check("apps list: background-only helpers are hidden from both lists unless there is an update to show") {
        func helper(_ name: String) -> InstalledApp {
            InstalledApp(name: name, path: "/Fake/\(name).app", bundleID: "com.example.\(name.lowercased())",
                         shortVersion: "1.0", build: "1.0", isBackgroundOnly: true)
        }
        let controller = makeController(outcomes: [
            outcome(app("Plain"), .upToDate),
            outcome(helper("QuietHelper"), .noSource, noSource: true),
            outcome(helper("BusyHelper"), .updateAvailable(offer("2.0")))])
        await runCheck(controller)
        let names = controller.rows.map(\.name)
        try expect(names == ["BusyHelper", "Plain", "QuietHelper"], "rows must still hold every checked app: \(names)")
        try expect(controller.rows.first { $0.name == "QuietHelper" }?.isBackgroundOnly == true, "flag lost on the row")
        try expect(controller.updatesRows.map(\.name).sorted() == ["BusyHelper", "Plain"], "Updates list: \(controller.updatesRows.map(\.name))")
        let listed = AppsListModel.visibleRows(controller.applicationsRows, query: "", filter: .all).map(\.name)
        try expect(listed == ["BusyHelper", "Plain"], "Applications list: \(listed)")
        try expect(controller.summary == "2 apps checked, 1 with updates available.", "summary counts hidden rows: \(controller.summary)")
    }
    check("apps list: rows are sorted by name") {
        let controller = await mixedController()
        let names = AppsListModel.visibleRows(Array(controller.rows.reversed()), query: "", filter: .all).map(\.name)
        try expect(names == ["Alpha", "Bravo", "Brew", "Feedless", "Patched", "Store", "Unlisted", "Zulu"], "order: \(names)")
    }

    check("apps list: search matches name and bundle ID, ignoring case") {
        let controller = await mixedController()
        @MainActor func names(_ q: String, _ f: AppsListFilter = .all) -> [String] { AppsListModel.visibleRows(controller.rows, query: q, filter: f).map(\.name) }
        try expect(names("brAV") == ["Bravo"], "name: \(names("brAV"))")
        try expect(names("VENDOR.special") == ["Bravo"], "bundle ID: \(names("VENDOR.special"))")
        try expect(names("  zulu ") == ["Zulu"], "trimmed: \(names("  zulu "))")
        try expect(names("nothing-like-this").isEmpty, "no match")
        try expect(names("br") == ["Bravo", "Brew"], "two matches: \(names("br"))")
        try expect(names("br", .updates) == ["Bravo", "Brew"] && names("alp", .updates).isEmpty, "search combines with the segment")
    }

    check("apps list: each segment filters correctly") {
        let controller = await mixedController()
        @MainActor func names(_ f: AppsListFilter) -> [String] { AppsListModel.visibleRows(controller.rows, query: "", filter: f).map(\.name) }
        try expect(names(.all).count == 8, "all")
        try expect(names(.updates) == ["Bravo", "Brew", "Store"], "updates: \(names(.updates))")
        try expect(names(.upToDate) == ["Alpha", "Zulu"], "up to date: \(names(.upToDate))")
        try expect(names(.noSource) == ["Feedless", "Patched", "Unlisted"], "no source: \(names(.noSource))")
        try expect(AppsListFilter.allCases.map(\.rawValue) == ["All", "Updates", "Up to date", "No source", "Hidden"], "segment titles")
        try expect(names(.hidden).isEmpty, "hidden with nothing hidden")
        try expect(AppsListModel.availableFilters(controller.applicationsRows).map(\.rawValue) == ["All", "Updates", "Up to date", "No source"],
                   "Hidden segment offered with nothing hidden")
    }

    check("apps list: hidden apps leave every segment but Hidden, which shows exactly them") {
        let controller = makeController(outcomes: [
            outcome(app("Alpha"), .upToDate), outcome(app("Bravo"), .updateAvailable(offer("2.0"))),
            noSourceOutcome("Feedless", .noPublicFeed), noSourceOutcome("Secret", .ignored),
            noSourceOutcome("Patched", .thisApp, id: NoSourceReason.patchedBundleID)],
                                        editCatalogue: { _, _ in })
        await runCheck(controller)
        @MainActor func names(_ f: AppsListFilter, _ q: String = "") -> [String] {
            AppsListModel.visibleRows(controller.applicationsRows, query: q, filter: f).map(\.name)
        }
        try expect(names(.all) == ["Alpha", "Bravo", "Feedless", "Patched"], "all: \(names(.all))")
        try expect(names(.updates) == ["Bravo"] && names(.upToDate) == ["Alpha"], "updates / up to date")
        try expect(names(.noSource) == ["Feedless", "Patched"], "no source: \(names(.noSource))")
        try expect(names(.hidden) == ["Secret"] && names(.hidden, "zzz").isEmpty, "hidden: \(names(.hidden))")
        try expect(AppsListModel.availableFilters(controller.applicationsRows).last == .hidden, "Hidden segment missing")
        try expect(AppsListModel.effectiveFilter(.hidden, rows: controller.applicationsRows) == .hidden, "hidden kept while an app is hidden")
        try expect(AppsListModel.countedRows(controller.applicationsRows, filter: .all) == 4
                   && AppsListModel.countedRows(controller.applicationsRows, filter: .hidden) == 1, "counts")
        let none = makeController(outcomes: [outcome(app("Alpha"), .upToDate)])
        await runCheck(none)
        try expect(AppsListModel.effectiveFilter(.hidden, rows: none.applicationsRows) == .all, "no fall back to All")
        let secret = try controller.rows.first { $0.name == "Secret" }.unwrap()
        try expect(secret.statusText == "Hidden" && secret.listStatus == "Hidden", "status: \(secret.statusText)")
        try expect(!controller.canIgnore(try controller.rows.first { $0.name == "Patched" }.unwrap()), "Patched can be hidden")
        try expect(controller.canIgnore(try controller.rows.first { $0.name == "Alpha" }.unwrap()), "Alpha cannot be hidden")
    }

    check("apps list: hidden apps stay out of All while a check runs") {
        let rig = Rig([outcome(app("Alpha"), .upToDate), noSourceOutcome("Secret", .ignored)])
        await runCheck(rig.controller)
        let hold = rig.hold()
        rig.controller.check()
        for _ in 0..<2000 where !rig.controller.rows.contains(where: { $0.status == .pending }) { await Task.yield() }
        try expect(rig.controller.phase == .checking && rig.controller.rows.contains { $0.status == .pending }, "check not in progress")
        let all = AppsListModel.visibleRows(rig.controller.applicationsRows, query: "", filter: .all).map(\.name)
        let hidden = AppsListModel.visibleRows(rig.controller.applicationsRows, query: "", filter: .hidden).map(\.name)
        try expect(all == ["Alpha"] && hidden == ["Secret"], "during a check: all \(all) hidden \(hidden)")
        try expect(AppsListModel.availableFilters(rig.controller.applicationsRows).contains(.hidden), "Hidden segment dropped during a check")
        hold.open(); await rig.settle()
        try expect(AppsListModel.visibleRows(rig.controller.applicationsRows, query: "", filter: .hidden).map(\.name) == ["Secret"], "after the check")
    }

    check("updates: a row offering an update shows only Update; Roll back moves to its menu") {
        let a = app("Alpha"), b = app("Bravo")
        let installer = FakeInstaller()
        installer.backups = [try backup(a, version: "0.9"), try backup(b, version: "0.8")]
        let controller = makeController(outcomes: [outcome(a, .updateAvailable(offer("2.0"))), outcome(b, .upToDate)], installer: installer)
        await runCheck(controller)
        let alpha = try controller.rows.first { $0.name == "Alpha" }.unwrap()
        let bravo = try controller.rows.first { $0.name == "Bravo" }.unwrap()
        try expect(alpha.offersUpdateAction && alpha.rollbackVersion == "0.9" && controller.canRollBack(alpha), "Alpha: \(alpha)")
        try expect(!bravo.offersUpdateAction && bravo.rollbackVersion == "0.8", "Bravo: \(bravo)")
        let shown = try paintedText(AppUpdatesView(controller: controller).frame(width: 820, height: 400))
        // paintedText joins each painted appearance with "||"; each must show exactly one Roll back (Bravo's).
        for paint in shown.components(separatedBy: "||") {
            let rollBacks = paint.components(separatedBy: "Roll back").count - 1
            try expect(rollBacks == 1, "Roll back buttons on screen: \(rollBacks) in \(paint)")
            try expect(paint.contains("Update"), "no Update button: \(paint)")
        }
    }

    check("apps list: status and source text for each kind of row") {
        let controller = await mixedController()
        @MainActor func row(_ n: String) throws -> AppUpdateRow { try controller.rows.first { $0.name == n }.unwrap() }
        let update = try row("Bravo"), current = try row("Alpha"), low = try row("Brew"), store = try row("Store")
        try expect(update.listStatus == "Update to 2.0" && update.sourceBadge == "Sparkle", "update: \(update.listStatus) \(update.sourceBadge ?? "-")")
        try expect(current.listStatus == "Up to date" && current.sourceBadge == "Electron", "up to date: \(current.listStatus) \(current.sourceBadge ?? "-")")
        try expect(low.sourceBadge == "Homebrew (unconfirmed)" && low.listStatus == "Update to 3.0", "low confidence: \(low.sourceBadge ?? "-") \(low.listStatus)")
        try expect(store.sourceBadge == "App Store" && store.listStatus == "Update to 5.0", "store: \(store.sourceBadge ?? "-") \(store.listStatus)")
        try expect(try row("Feedless").listStatus == "No public update feed" && row("Feedless").sourceBadge == nil, "no feed")
        try expect(try row("Unlisted").listStatus == "Updates through the App Store", "not listed")
        try expect(try row("Patched").listStatus == "This app", "this app")
        // A plain Homebrew match with confidence has no suffix.
        let brew = UpdateSource.homebrewCask(token: "ok")
        let sure = makeController(outcomes: [outcome(app("Sure"), .upToDate, source: brew)])
        await runCheck(sure)
        try expect(sure.rows[0].sourceBadge == "Homebrew", "confident homebrew: \(sure.rows[0].sourceBadge ?? "-")")
        try expect(UpdateSource.githubRelease(repository: GitHubRepository("a/b")!).kind == "github", "the GitHub badge's kind")
    }

    check("apps list: an App Store copy says App Store, even when the catalogue looks its version up at Homebrew") {
        func word(appStore: Bool) -> InstalledApp {
            InstalledApp(name: "Word", path: "/Fake/Word.app", bundleID: "com.microsoft.Word", shortVersion: "16.118.1",
                         build: "16.118.1", isAppStore: appStore)
        }
        let cask = UpdateSource.homebrewCask(token: "microsoft-word")
        for (appStore, badge, detail) in [(true, "App Store", ""), (false, "Homebrew", "microsoft-word")] {
            let controller = makeController(outcomes: [outcome(word(appStore: appStore), .upToDate, source: cask)])
            await runCheck(controller)
            let row = try controller.rows.first.unwrap()
            try expect(row.sourceBadge == badge, "badge: \(row.sourceBadge ?? "-"), expected \(badge)")
            let cells = AppsListCSV.text(controller.rows).components(separatedBy: "\r\n")[1].components(separatedBy: ",")
            try expect(cells[6] == badge && cells[7] == detail, "export: \(cells)")
        }
    }

    check("apps list: only a real, still-listed .app folder can be revealed") {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("patched-applist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let real = base.appendingPathComponent("Real.app"), link = base.appendingPathComponent("Link.app")
        let notApp = base.appendingPathComponent("Plain"), file = base.appendingPathComponent("File.app")
        let dirLink = base.appendingPathComponent("DirLink")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try fm.createDirectory(at: notApp, withIntermediateDirectories: true)
        try Data().write(to: file)
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        try fm.createSymbolicLink(at: dirLink, withDestinationURL: base)
        try expect(AppRevealCheck.isRevealable(real.path), "real app refused")
        for bad in [link.path, notApp.path, file.path, dirLink.appendingPathComponent("Real.app").path,
                    base.appendingPathComponent("Missing.app").path, "Relative.app"] {
            try expect(!AppRevealCheck.isRevealable(bad), "accepted \(bad)")
        }
        // Through the action: the row must still be in the controller's rows, and the path must still be good.
        func installed(_ url: URL) -> InstalledApp {
            InstalledApp(name: url.deletingPathExtension().lastPathComponent, path: url.path, bundleID: "com.example.x",
                         shortVersion: "1.0", build: "1.0")
        }
        let apps = [real, link, base.appendingPathComponent("Missing.app")].map(installed)
        let controller = makeController(outcomes: apps.map { outcome($0, .upToDate) })
        await runCheck(controller)
        let installer = FakeInstaller()
        let other = makeController(outcomes: [outcome(installed(real), .upToDate)], installer: installer)
        await runCheck(other)
        let revealer = FakeRevealer()
        let actions = AppsListActions(revealer: revealer, showUpdate: { _ in }, currentRows: { controller.rows })
        @MainActor func row(_ n: String) throws -> AppUpdateRow { try controller.rows.first { $0.name == n }.unwrap() }
        try expect(actions.showInFinder(try row("Real")), "real row refused")
        try expect(revealer.paths == [real.path], "revealed: \(revealer.paths)")
        try expect(!actions.showInFinder(try row("Link")) && !actions.showInFinder(try row("Missing")), "bad row accepted")
        // A row the controller no longer lists (a stale view row) is refused even if the folder is fine.
        let gone = actions.showInFinder(other.rows[0])
        try expect(gone, "same path is still listed, so it is allowed")
        let empty = AppsListActions(revealer: revealer, showUpdate: { _ in }, currentRows: { [] })
        try expect(!empty.showInFinder(try row("Real")), "removed row accepted")
        try expect(revealer.paths == [real.path, real.path], "unexpected reveals: \(revealer.paths)")
    }

    check("apps list: Show in Updates through the session starts nothing") {
        let installer = FakeInstaller()
        let controller = await mixedController(installer: installer)
        let opener = RecordingOpener()
        let nav = ShellNavigation(destination: .applications)
        let session = NativeClientSession(navigation: nav, appUpdates: controller, urlOpener: opener)
        let rowsBefore = controller.rows, eventsBefore = installer.recorder.events
        var shown: [String] = []
        let actions = AppsListActions(revealer: FakeRevealer(), showUpdate: { shown.append($0); _ = session.showUpdate(id: $0) },
                                      currentRows: { controller.rows })
        let bravo = try controller.rows.first { $0.name == "Bravo" }.unwrap()
        let zulu = try controller.rows.first { $0.name == "Zulu" }.unwrap()
        actions.showInUpdates(bravo)
        actions.showInUpdates(zulu)
        try expect(shown == [bravo.id], "show in Updates: \(shown)")
        try expect(nav.destination == .updates && controller.focusedRowID == bravo.id, "did not navigate and focus")
        try expect(controller.rows == rowsBefore, "rows changed")
        try expect(installer.recorder.events == eventsBefore, "installer or scanner reached: \(installer.recorder.events)")
        try expect(opener.nothingOpened, "something was opened")
        try expect(controller.updateAllInvocations == 0 && controller.phase == .idle, "Update All or a check started")
    }

    check("apps list: in the narrowest window every button and control stays inside the margins; written to PATCHED_NARROW_PNGS") {
        // The narrowest list: the smallest window, beside the widest sidebar (280) and its divider.
        let narrowest = NativeClientRootView.minimumWidth - 281
        try expect(NSHostingController(rootView: NativeClientRootView(session: NativeClientSession(navigation: ShellNavigation(destination: .applications))))
            .sizeThatFits(in: NSSize(width: 100, height: 100)).width >= NativeClientRootView.minimumWidth, "the window can be made narrower")
        func long(_ name: String, store: Bool = false) -> InstalledApp {
            InstalledApp(name: name, path: "/Fake/\(name).app", bundleID: "com.example." + name.filter(\.isLetter).lowercased(),
                         shortVersion: "16.118.1", build: "16.118.26121500", isAppStore: store)
        }
        let movable = long("Movable App With A Long Name", store: true), back = long("Rolled Back App With A Long Name")
        let installer = FakeInstaller()
        installer.backups = [try backup(back, version: "16.117.0")]
        // The rows with the most buttons, and a hidden app, which adds the Hidden segment.
        let controller = makeController(outcomes: [
            storeOutcome(movable, version: "16.119.26122900"), outcome(back, .upToDate),
            outcome(long("Updatable App With A Long Name"), .updateAvailable(offer("16.119.26122900"))),
            noSourceOutcome("Secret", .ignored)], installer: installer, editCatalogue: { _, _ in })
        let swap = AppStoreSwap(name: movable.name, bundleID: movable.bundleID!, teamID: "TEAM123456", appStoreID: 77,
                                source: .homebrewCask(token: "movable"), data: .stays, caution: nil)
        let seen = MemoryAppStoreMoveStore(); seen.noteSeen = true
        controller.appStoreMoves = AppStoreMoveSupport(swap: { $1 == swap.bundleID ? swap : nil }, entry: { _ in nil }, store: seen, reveal: { _ in })
        await runCheck(controller)
        let rows = controller.applicationsRows
        try expect(rows.filter { controller.offersUninstall($0) }.count >= 3 && controller.movableAppStoreRows.count == 1
                   && AppsListModel.availableFilters(rows).contains(.hidden), "the fixture lost a button")
        for width in [narrowest, NativeClientRootView.minimumWidth - 201, NativeClientRootView.minimumWidth] {
            for (name, png) in [("applications", try paintView(AppsListView(controller: controller, showUpdate: { _ in }), width: width, height: 440)),
                                ("updates", try paintView(AppUpdatesView(controller: controller), width: width, height: 440))] {
                if let output = ProcessInfo.processInfo.environment["PATCHED_NARROW_PNGS"] {
                    try png.write(to: URL(fileURLWithPath: "\(output)/\(name)-\(Int(width)).png"))
                }
                let image = try NSBitmapImageRep(data: png).unwrap(), scale = image.pixelsWide / Int(width)
                func inked(_ from: Int, _ to: Int) -> Int {
                    var count = 0
                    for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
                        for x in (from * scale)..<(to * scale) {
                            // Any colour counts: the … menus take the Mac's accent colour.
                            guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                            if min(c.redComponent, c.greenComponent, c.blueComponent) < 0.9 { count += 1 }
                        }
                    }
                    return count
                }
                try expect(inked(Int(width) - 6, Int(width)) == 0 && inked(0, 6) == 0, "\(name) runs past the edge at \(Int(width))")
                try expect(inked(Int(width) - 42, Int(width) - 20) > 60, "no … menus in the right-hand column of \(name) at \(Int(width))")
            }
            let text = try paintedText(AppsListView(controller: controller, showUpdate: { _ in }).frame(width: width, height: 440))
            for title in ["Search by name", "Export CSV", "No source", "Hidden", "Move", "Uninstall"] {
                try expect(text.contains(title), "\(title) is squeezed or cut off at \(Int(width)): \(text)")
            }
        }
        // The window's usual 1009 points beside a 200-point sidebar: one line, so where a second would be is empty.
        let usual = try NSBitmapImageRep(data: try paintView(AppsListView(controller: controller, showUpdate: { _ in }), width: 808, height: 440)).unwrap()
        let scale = usual.pixelsWide / 808
        for y in (99 * scale)..<(108 * scale) {
            for x in stride(from: 20 * scale, to: 788 * scale, by: 2) {
                try expect((usual.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent ?? 1) > 0.95, "the controls wrap in the usual window (x \(x), y \(y))")
            }
        }
    }

    check("uninstall messages: each likely refusal has its own words, and a failed move says the app is still installed") {
        func text(_ refusal: any Error) -> String { AppUpdatesController.uninstallFailure(name: "Example", refusal) }
        struct Other: Error {}
        let general = text(Other())
        let own: [InstallRefusal] = [.io("x"), .privilegedReplaceFailed("x"), .notEnoughSpace("x"), .unsafePath("x"), .bundleNotFound("x"),
                                     .busy("x"), .unfinishedTransaction("x"), .adminDenied("x"), .needsAdmin("x"), .appRunning("x")]
        try expect(Set(own.map(text)).count == own.count && !own.map(text).contains(general), "shared words: \(own.map(text))")
        for refusal in [own[0], own[1]] { try expect(text(refusal).contains("still installed"), text(refusal)) }
        try expect(general.contains("still in place") && text(InstallRefusal.unsafeSymlink("x")) == text(own[3]), general)
    }

    check("apps list: Export CSV lists every app found, with updates marked, and only after a check") {
        let empty = makeController(outcomes: [outcome(app("Alpha"), .upToDate)])
        try expect(!AppsListView.exportEnabled(empty), "export offered before any check")
        let controller = await mixedController()
        try expect(AppsListView.exportEnabled(controller), "export not offered after a check")
        let lines = AppsListCSV.text(controller.rows).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        try expect(lines.first == AppsListCSV.header.joined(separator: ","), "header: \(lines.first ?? "")")
        try expect(lines.count == controller.rows.count + 1 && AppsListCSV.count(controller.rows) == controller.rows.count,
                   "not every app exported: \(lines.count - 1) of \(controller.rows.count)")
        let names = lines.dropFirst().map { String($0.prefix { $0 != "," }) }
        try expect(names == ["Alpha", "Bravo", "Brew", "Feedless", "Patched", "Store", "Unlisted", "Zulu"], "order: \(names)")
        // Splits on commas outside quotes, as a spreadsheet reads the line (status texts can hold commas).
        func cells(_ text: String) -> [String] {
            var out: [String] = [], current = "", quoted = false
            var chars = Array(text)[...]
            while let c = chars.popFirst() {
                if c == "\"" {
                    if quoted, chars.first == "\"" { current.append("\""); chars.removeFirst() } else { quoted.toggle() }
                } else if c == ",", !quoted { out.append(current); current = "" } else { current.append(c) }
            }
            out.append(current)
            return out
        }
        for found in lines { try expect(cells(found).count == AppsListCSV.header.count, "wrong cell count: \(found)") }
        func line(_ name: String) throws -> [String] {
            guard let found = lines.first(where: { $0.hasPrefix(name + ",") }) else { throw CheckFailure(description: "no line for \(name)") }
            return cells(found)
        }
        let bravo = try line("Bravo"), zulu = try line("Zulu"), brew = try line("Brew"), store = try line("Store")
        try expect(bravo[1] == "com.vendor.Special" && bravo[3] == "2.0" && bravo[4] == "Yes", "Bravo: \(bravo)")
        try expect(zulu[3] == "" && zulu[4] == "No" && zulu[5] == "Up to date", "Zulu: \(zulu)")
        try expect(brew[4] == "Yes" && brew.contains("low") && brew.contains("Homebrew (unconfirmed)"), "Brew: \(brew)")
        try expect(store[4] == "Yes" && store[6] == "App Store" && store[5] == controller.rows.first { $0.name == "Store" }?.statusText, "Store: \(store)")
        try expect(AppsListCSV.fileName(at: Date(timeIntervalSince1970: 1_765_000_000), calendar: Calendar(identifier: .gregorian))
                   .hasPrefix("Patched apps 2025-12-"), "file name: \(AppsListCSV.fileName())")
        let view = try String(contentsOfFile: sourcesRoot() + "/PatchedClient/AppsListView.swift", encoding: .utf8)
        for token in ["Text(\"Export CSV…\")", ".disabled(!Self.exportEnabled(controller))", "AppsListCSV.text(rows)", "let rows = controller.rows",
                      "panel.allowedContentTypes = [.commaSeparatedText]",
                      // As wide as Check Again. RightEdgeChecks measures where both end.
                      "ColumnButtonLabel(Text(\"Export CSV…\"), column: UpdatesButtonColumn.trailing)", ".padding(.leading, 12 - 10)"] {
            try expect(view.contains(token), "Applications list lacks \(token)")
        }
    }
    check("apps list: Check Now stays after a check, and a catalogue failure is explained") {
        let controller = await mixedController()
        let revealer = FakeRevealer()
        @MainActor func shown(_ c: AppUpdatesController) throws -> String { try paintedText(AppsListView(controller: c, revealer: revealer, showUpdate: { _ in })) }
        try expect(controller.hasChecked && AppsListView.checkNowEnabled(controller), "Check Now not available after a check")
        let after = try shown(controller)
        try expect(after.contains("checked"), "header subtitle missing: \(after)")
        // The header's right-hand corner holds the button: its border and text are not white.
        let rep = try NSBitmapImageRep(data: paintView(AppsListView(controller: controller, revealer: revealer, showUpdate: { _ in }), width: 820, height: 560)).unwrap()
        let scale = CGFloat(rep.pixelsWide) / 820
        var inked = 0
        for x in Int(700 * scale)..<Int(800 * scale) { for y in Int(18 * scale)..<Int(50 * scale) {
            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.redComponent < 0.8 { inked += 1 }
        } }
        try expect(inked > 40, "Check Now not drawn after a check (\(inked) dark pixels)")
        // The check button matches the Updates screen's: same title as Updates, in the header's right-hand corner (above).
        try expect(after.contains("Check Again") && !after.contains("Check Now"), "Applications check button title: \(after)")
        // ...and in the same place as on Updates: the button's right-hand edge lands on the same column of pixels.
        func rightEdge(_ data: Data) throws -> Int {
            let rep = try NSBitmapImageRep(data: data).unwrap()
            let scale = CGFloat(rep.pixelsWide) / 820
            for x in stride(from: Int(819 * scale), through: Int(500 * scale), by: -1) {
                for y in Int(18 * scale)..<Int(50 * scale) {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.redComponent < 0.8 { return Int(CGFloat(x) / scale) }
                }
            }
            return -1
        }
        let appsEdge = try rightEdge(paintView(AppsListView(controller: controller, revealer: revealer, showUpdate: { _ in }), width: 820, height: 560))
        let updatesEdge = try rightEdge(paintView(AppUpdatesView(controller: controller), width: 820, height: 560))
        try expect(appsEdge > 0 && abs(appsEdge - updatesEdge) <= 2,
                   "Applications check button not where Updates has it (right edge \(appsEdge) vs \(updatesEdge))")
        let broken = Counter()
        let failing = makeController(outcomes: [outcome(app("Alpha"), .upToDate)], catalogue: { broken.value > 0 ? "/x/catalogue.json: not a JSON object" : nil })
        _ = broken.next()
        await failing.refreshInstallerState()
        let text = try shown(failing)
        try expect(text.contains("paused") && text.contains("JSON object"), "failure text missing: \(text)")
        try expect(text.contains("Try again"), "no recovery action: \(text)")
        try expect(!AppsListView.checkNowEnabled(failing), "Check Now should be disabled while the catalogue is unusable")
        let slow = makeController(outcomes: [outcome(app("Alpha"), .upToDate)])
        slow.check()
        try expect(!AppsListView.checkNowEnabled(slow), "Check Now should be disabled while checking")
        await slow.waitUntilIdle()
    }

    check("apps list: the Applications destination renders AppsListView, driven by the Updates controller") {
        let source = try String(contentsOfFile: sourcesRoot() + "/PatchedClient/NativeClientSession.swift", encoding: .utf8)
        let start = try source.range(of: "case .applications:").unwrap()
        let tail = String(source[start.upperBound...])
        let branch = String(tail[..<(tail.range(of: "case .updates:")?.lowerBound ?? tail.endIndex)])
        try expect(branch.contains("AppsListView(controller: session.appUpdates"), "destination: \(branch)")
        let updatesView = try String(contentsOfFile: sourcesRoot() + "/PatchedClient/AppUpdatesView.swift", encoding: .utf8)
        try expect(updatesView.contains("row.sourceBadge") && !updatesView.contains("Text(verbatim: row.source)"), "Updates view shows raw source strings")
        try expect(!branch.contains("LocalApplicationsView") && !branch.contains("session.applications"), "legacy view still used")
        // And painted for real: the root view on the Applications destination shows the rows.
        let controller = await mixedController()
        let nav = ShellNavigation(destination: .applications)
        let session = NativeClientSession(navigation: nav, appUpdates: controller, urlOpener: RecordingOpener())
        let fake = FakeIconProvider(); controller.iconProvider = fake
        let png = try paintView(NativeClientRootView(session: session), width: 900, height: 640)
        try expect(png.count > 5_000, "blank")
        try expect(fake.requested.contains("/Fake/Alpha.app"), "icons were not requested for the list rows")
    }

    check("apps list: render with long names and every status") {
        let cask = UpdateSource.homebrewCask(token: "low")
        let electron = UpdateSource.electron(feed: URL(string: "https://example.com/latest-mac.yml")!)
        let controller = makeController(outcomes: [
            outcome(app("Adobe Creative Cloud Desktop Application With A Very Long Name"), .updateAvailable(offer("12.4.1.99"))),
            outcome(app("Alpha"), .upToDate, source: electron),
            outcome(app("Brew Low Confidence"), .updateAvailable(offer("3.0", source: cask)), source: cask, low: true),
            storeOutcome(app("Pages")),
            noSourceOutcome("Feedless", .noPublicFeed), noSourceOutcome("Unlisted", .appStoreNotListed),
            noSourceOutcome("Patched", .thisApp, id: NoSourceReason.patchedBundleID),
            outcome(app("Zulu"), .upToDate)])
        controller.iconProvider = FakeIconProvider()
        await runCheck(controller)
        let revealer = FakeRevealer()
        let light = try paintView(AppsListView(controller: controller, revealer: revealer, showUpdate: { _ in }), width: 820, height: 560)
        let dark = try paintView(AppsListView(controller: controller, revealer: revealer, showUpdate: { _ in }), width: 820, height: 560, dark: true)
        let empty = try paintView(AppsListView(controller: makeController(outcomes: []), revealer: revealer, showUpdate: { _ in }), width: 820, height: 560)
        try expect(light.count > 5_000 && light != dark && light != empty, "renders look wrong")
        let dir = "/private/tmp/claude-501/-Users-andybridson-Development/c6e254ca-213f-4635-bb4d-d24e69057d29/scratchpad"
        if ProcessInfo.processInfo.environment["PATCHED_APPS_LIST_PNG"] != nil {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try light.write(to: URL(fileURLWithPath: dir + "/apps-tab.png"))
            try dark.write(to: URL(fileURLWithPath: dir + "/apps-tab-dark.png"))
            try empty.write(to: URL(fileURLWithPath: dir + "/apps-tab-empty.png"))
        }
        try expect(revealer.paths.isEmpty, "painting must not act")
    }
}

/// The text recognised in a painted view, so a check can say a message really is on screen.
@MainActor func paintedText<V: View>(_ view: V) throws -> String {
    let png = try paintView(view, width: 820, height: 560)
    guard let painted = NSImage(data: png)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw CheckFailure(description: "no image") }
    // Text recognition misses some small native button titles at 1x and misreads some digits at 2x, so the
    // result is what either reading of the same pixels finds.
    guard let context = CGContext(data: nil, width: painted.width * 2, height: painted.height * 2, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw CheckFailure(description: "no context") }
    context.interpolationQuality = .high
    context.draw(painted, in: CGRect(x: 0, y: 0, width: painted.width * 2, height: painted.height * 2))
    guard let enlarged = context.makeImage() else { throw CheckFailure(description: "no enlarged image") }
    return try [painted, enlarged].map { image in
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
    }.joined(separator: " || ")
}
