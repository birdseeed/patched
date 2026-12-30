import Foundation
import SwiftUI
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// Everything at the right of a list screen ends on one line, measured in the drawn pixels: the header's button, Export CSV…,
// the divider, and the "…" of every row (the drawn circle itself, not its click area).

/// One drawn thing touching the right-hand line, in points from the left of the view.
private struct Item: CustomStringConvertible {
    let top, height, left, right: CGFloat
    var description: String { "[y \(top) h \(height) x \(left)–\(right)]" }
}

/// Draws at two pixels per point, whatever screen the Mac has, with or without a scroll bar that takes up room.
@MainActor private func draw<V: View>(_ view: V, width: CGFloat, height: CGFloat, dark: Bool, scrollBar: Bool) throws -> NSBitmapImageRep {
    _ = NSApplication.shared.setActivationPolicy(.prohibited)
    let host = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .top)
        .background(dark ? Color.black : Color.white).environment(\.colorScheme, dark ? .dark : .light))
    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    defer { window.close() }
    func scrollViews(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews) }
    let deadline = Date().addingTimeInterval(0.4)
    while Date() < deadline {
        host.layoutSubtreeIfNeeded()
        for scroll in scrollViews(host) {
            scroll.scrollerStyle = scrollBar ? .legacy : .overlay
            scroll.autohidesScrollers = !scrollBar
        }
        _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    for scroll in scrollViews(host) {
        let taken = scroll.frame.width - scroll.contentSize.width
        try expect(scrollBar ? taken > 10 : taken == 0, "the scroll bar takes \(taken) points")
    }
    let rep = try NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width) * 2, pixelsHigh: Int(height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0).unwrap()
    rep.size = host.bounds.size
    host.cacheDisplay(in: host.bounds, to: rep)
    return rep
}

/// What is drawn in the last 50 points before the margin (and up to 2 points into it), from the top down.
private func items(_ rep: NSBitmapImageRep, width: CGFloat) throws -> [Item] {
    let data = try rep.bitmapData.unwrap(), row = rep.bytesPerRow, edge = Int(width - 20) * 2
    func differs(_ x: Int, _ y: Int) -> Bool {
        let a = data + y * row + x * 4, b = data + y * row + (edge + 4) * 4
        return (0..<3).contains { abs(Int(a[$0]) - Int(b[$0])) > 5 }
    }
    let strip = (edge - 100)..<(edge + 4)
    var found: [Item] = [], y = 0
    while y < rep.pixelsHigh {
        guard strip.contains(where: { differs($0, y) }) else { y += 1; continue }
        let top = y
        while y < rep.pixelsHigh, strip.contains(where: { differs($0, y) }) { y += 1 }
        guard y < rep.pixelsHigh else { break }
        let right = strip.last { x in (top..<y).contains { differs(x, $0) } }!
        let middle = (top + y) / 2
        var left = strip.last { differs($0, middle) }!
        while left > 0, differs(left - 1, middle) { left -= 1 }
        found.append(Item(top: CGFloat(top) / 2, height: CGFloat(y - top) / 2, left: CGFloat(left) / 2, right: CGFloat(right + 1) / 2))
    }
    return found
}

@MainActor func registerRightEdgeChecks() {
    check("right edge: buttons, divider and the … circles end on one line on Applications, Updates and History; written to PATCHED_EDGE_PNGS") {
        let installer = FakeInstaller()
        // The hidden app adds the Hidden segment, which makes the row with Export CSV… as full as it gets.
        let hidden = AppCheckOutcome(app: app("Secret"), teamID: nil, source: nil, lowConfidence: false, installable: false, result: .noSource, noSourceReason: .ignored)
        let controller = makeController(outcomes: (1...12).map { outcome(app("App \($0)"), $0 < 9 ? .updateAvailable(offer("2.0")) : .upToDate) } + [hidden],
                                        installer: installer, editCatalogue: { _, _ in })
        await runCheck(controller)
        let past = HistoryRun(startedAt: Date(), finishedAt: Date(), trigger: .scheduled, appsChecked: 4, updatesFound: 0, items: [])
        let store = MemoryHistoryStore(runs: [past]), history = HistoryController(store: { store })
        history.reload()
        let screens: [(String, AnyView, [String])] = [
            ("applications", AnyView(AppsListView(controller: controller, showUpdate: { _ in })), ["check", "export", "divider", "menu"]),
            ("updates", AnyView(AppUpdatesView(controller: controller)), ["check", "divider", "menu"]),
            ("banner", AnyView(AppUpdatesView(controller: controller, whatsNew: WhatsNewNotice(version: "0.7.2", store: MemoryWhatsNewStore(), opener: RecordingOpener()))),
             ["check", "what's new", "divider", "menu"]),
            ("history", AnyView(HistoryView(history: history, updates: controller)), ["export", "divider"])]
        var problems: [String] = []
        for width in [NativeClientRootView.minimumWidth - 281, 720, 808] {
            for (dark, scrollBar) in [(false, false), (true, false), (false, true), (true, true)] {
                for (name, view, order) in screens {
                    if name == "history" || name == "banner", scrollBar { continue }
                    let label = "\(name)-\(Int(width))" + (dark ? "-dark" : "") + (scrollBar ? "-scrollbar" : "")
                    let rep = try draw(view, width: width, height: 440, dark: dark, scrollBar: scrollBar)
                    if let output = ProcessInfo.processInfo.environment["PATCHED_EDGE_PNGS"] {
                        try rep.representation(using: .png, properties: [:]).unwrap().write(to: URL(fileURLWithPath: "\(output)/\(label).png"))
                    }
                    let all = try items(rep, width: width)
                    if ProcessInfo.processInfo.environment["PATCHED_EDGE_PNGS"] != nil { print(label, all.prefix(6)) }
                    let edge = width - 20
                    guard all.count >= order.count else { problems.append("\(label): only \(all)"); continue }
                    for (item, kind) in zip(all, order) {
                        // macOS draws a button's hairline border just outside its frame, by up to a point.
                        let button = kind != "divider" && kind != "menu", end = button ? edge...(edge + 1) : edge...edge
                        if !end.contains(item.right) { problems.append("\(label): the \(kind) ends at \(item.right), not \(end)") }
                        if kind == "divider", item.height > 1 { problems.append("\(label): no divider at \(item)") }
                        if kind == "menu", !(12...22).contains(item.right - item.left) { problems.append("\(label): no … circle at \(item)") }
                    }
                    // The rows further down as well, except one cut off by the bottom of the list, 20 points up.
                    for item in all.dropFirst(order.count) where item.top + item.height < 440 - 20 && item.right != edge { problems.append("\(label): \(item) does not end at \(edge)") }
                    // In dark mode a button's fill stands out, so its other edge can be measured as well.
                    if dark, name == "applications" || name == "banner", all[0].left != all[1].left || all[0].right - all[0].left < 60 {
                        problems.append("\(label): the buttons start at \(all[0].left) and \(all[1].left)")
                    }
                }
            }
        }
        try expect(problems.isEmpty, problems.joined(separator: "; "))
    }
}
