import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// Moving an app from the App Store and the way back, from the … menu to the result. The installer, the opener and
// Finder are recorders: nothing real is moved or opened.

@MainActor private final class MoveWorld {
    let controller: AppUpdatesController
    let installer = FakeInstaller()
    let opener = RecordingOpener()
    let store = MemoryAppStoreMoveStore()
    var revealed: [String] = []
    /// Paths that hold the App Store copy.
    var storeCopies: Set<String> = ["/Fake/Store.app"]
    let entry: AppStoreSwap

    init(data: AppStoreSwap.DataOutcome = .stays, helper: Bool = true, open: Bool = false) async {
        entry = AppStoreSwap(name: "Store", bundleID: "com.example.store", teamID: "TEAM123456", appStoreID: 77,
                             source: .homebrewCask(token: "store"), data: data)
        let other = outcome(app("Plain"), .updateAvailable(offer("2.0")))
        controller = makeController(outcomes: [storeOutcome(storeApp("Store")), storeOutcome(storeApp("Unlisted")), other], installer: installer)
        controller.urlOpener = opener
        controller.helperActive = { helper }
        controller.appIsRunning = { _, _ in open }
        let entry = entry
        controller.appStoreMoves = AppStoreMoveSupport(
            swap: { [weak self] path, id in self?.storeCopies.contains(path) == true && id == entry.bundleID ? entry : nil },
            entry: { $0 == entry.bundleID ? entry : nil }, store: store, reveal: { [weak self] in self?.revealed.append($0) })
        await runCheck(controller)
    }
    var row: AppUpdateRow { get throws { try controller.rows.first { $0.name == "Store" }.unwrap() } }
    func named(_ name: String) throws -> AppUpdateRow { try controller.rows.first { $0.name == name }.unwrap() }
    var moves: [String] { installer.recorder.events.filter { $0.hasPrefix("move") } }
}

@MainActor func registerAppStoreMoveChecks() {
    check("app store move: offered only for a listed App Store copy, and never by a controller without the list") {
        let w = await MoveWorld()
        try expect(w.controller.appStoreMove(try w.row) == w.entry, "not offered")
        try expect(w.controller.appStoreMove(try w.named("Unlisted")) == nil && w.controller.appStoreMove(try w.named("Plain")) == nil, "offered")
        try expect(w.controller.appStoreReturn(try w.row) == nil, "way back offered before a move")
        w.controller.appStoreMoves = nil
        try expect(w.controller.appStoreMove(try w.row) == nil, "offered without a list")
    }
    check("app store move: asks first and says what happens to the data; Cancel does nothing") {
        for data in [AppStoreSwap.DataOutcome.stays, .signInAgain, .settingsStartAgain] {
            let w = await MoveWorld(data: data)
            w.controller.askToMoveFromAppStore(id: try w.row.id)
            let prompt = try w.controller.appStorePrompt.unwrap()
            try expect(prompt.kind == .move(w.entry), "\(prompt.kind)")
            try expect(prompt.message.contains("sign in again") == (data == .signInAgain), prompt.message)
            try expect(prompt.message.contains("Go Back to the App Store…") && prompt.message.contains("Apple Account"), prompt.message)
            try expect(!prompt.message.contains("\u{2014}") && !prompt.message.contains("is open"), prompt.message)
            w.controller.dismissAppStorePrompt()
            await w.controller.waitUntilIdle()
            try expect(w.moves.isEmpty && w.controller.appStorePrompt == nil, "moved without a yes")
        }
    }
    check("app store move: with the admin helper off it says so and changes nothing") {
        let w = await MoveWorld(helper: false)
        w.controller.askToMoveFromAppStore(id: try w.row.id)
        let prompt = try w.controller.appStorePrompt.unwrap()
        try expect(prompt.kind == .notice && prompt.message.contains("Settings"), "\(prompt)")
        w.controller.confirmAppStorePrompt(prompt); await w.controller.waitUntilIdle()
        try expect(w.moves.isEmpty, "moved")
    }
    check("app store move: a yes moves that one app, says so, and from then on offers the way back") {
        let w = await MoveWorld()
        w.controller.askToMoveFromAppStore(id: try w.row.id)
        let prompt = try w.controller.appStorePrompt.unwrap()
        w.installer.moveHandler = { [world = w.installer.world] _, path in
            let moved = InstalledApp(name: "Store", path: path, bundleID: "com.example.store", shortVersion: "2.0", build: "2.0")
            world?[path] = outcome(moved, .upToDate)
            return AppUpdateReport(status: "moved_from_app_store", fromVersion: "1.0", toVersion: "2.0", backupFolder: "/b")
        }
        await runOperation(w.controller) { w.controller.confirmAppStorePrompt(prompt) }
        w.storeCopies = []
        try expect(w.moves == ["move Store.app quit=false"], "\(w.moves)")
        try expect(w.controller.appStorePrompt?.kind == .notice && w.controller.appStorePrompt?.message.contains("up to date") == true,
                   "\(String(describing: w.controller.appStorePrompt))")
        let row = try w.row
        try expect(row.activity == .idle && row.installedVersion.hasPrefix("2.0") && row.status == .upToDate, "\(row)")
        try expect(w.controller.appStoreMove(row) == nil && w.controller.appStoreReturn(row) == w.entry, "way back not offered")
        // The way back shows the app in Finder and opens its page. Patched deletes nothing.
        w.controller.askToReturnToAppStore(id: row.id)
        let back = try w.controller.appStorePrompt.unwrap()
        try expect(back.message.contains("Bin"), back.message)
        w.controller.confirmAppStorePrompt(back)
        try expect(w.revealed == [row.path] && w.opener.urls == [AppStoreLinks.appURL(trackID: 77)], "\(w.revealed) \(w.opener.urls)")
    }
    check("app store move: an open app is quit only if the question said so") {
        let w = await MoveWorld(open: true)
        w.controller.askToMoveFromAppStore(id: try w.row.id)
        let prompt = try w.controller.appStorePrompt.unwrap()
        try expect(prompt.message.contains("Store is open. Patched will quit it and reopen it."), prompt.message)
        await runOperation(w.controller) { w.controller.confirmAppStorePrompt(prompt) }
        try expect(w.moves == ["move Store.app quit=true"], "\(w.moves)")
    }
    check("app store move: a refusal is explained, changes nothing and offers no way back") {
        for refusal in [InstallRefusal.appStoreSwap(.older, "1 < 2"), .appStoreSwap(.dataWouldNotCarryOver, "x"),
                        .appStoreSwap(.notOffered, "x"), .adminReplaceUnavailable("x"), .signatureInvalid("/x"), .appRunning("pid 4")] {
            let w = await MoveWorld()
            w.installer.moveHandler = { _, _ in throw refusal }
            w.controller.askToMoveFromAppStore(id: try w.row.id)
            let prompt = try w.controller.appStorePrompt.unwrap()
            await runOperation(w.controller) { w.controller.confirmAppStorePrompt(prompt) }
            let shown = try w.controller.appStorePrompt.unwrap()
            try expect(shown.title == "Store wasn't moved", shown.title)
            for technical in ["/", "pid", "_", "[", "\u{2014}"] { try expect(!shown.message.contains(technical), "\(refusal.code): \(shown.message)") }
            try expect(try w.row.activity == .idle && w.store.moved.isEmpty && w.controller.appStoreReturn(try w.row) == nil, refusal.code)
        }
    }
    check("app store move: a question asked before a new check counts for nothing") {
        let w = await MoveWorld()
        w.controller.askToMoveFromAppStore(id: try w.row.id)
        let prompt = try w.controller.appStorePrompt.unwrap()
        await runCheck(w.controller)
        try expect(w.controller.appStorePrompt == nil, "the question stayed up")
        w.controller.confirmAppStorePrompt(prompt); await w.controller.waitUntilIdle()
        try expect(w.moves.isEmpty, "moved")
    }
    check("app store move: Update All and automatic updates never move an app") {
        let w = await MoveWorld()
        w.controller.updateAll(); await w.controller.waitUntilIdle()
        try expect(w.moves.isEmpty, "Update All moved an app")
        let sources = try String(contentsOfFile: sourcesRoot() + "/PatchedClient/AppUpdatesController.swift", encoding: .utf8)
        try expect(sources.components(separatedBy: "installer.moveFromAppStore(").count == 2, "more than one way to move an app")
    }
    check("app store move: not offered where an organisation manages Patched") {
        struct Forced: ManagedPreferenceReading {
            let key: String
            func isForced(_ other: String) -> Bool { other == key }
            func forcedValue(forKey other: String) -> Any? { nil }
        }
        try expect(AppStoreMoveSupport.isManaged(Forced(key: "AdminHelperEnabled")) && AppStoreMoveSupport.isManaged(Forced(key: "SelfServiceCatalogue")), "managed")
        try expect(!AppStoreMoveSupport.isManaged(Forced(key: "SomethingElse")), "not managed")
    }
}
