import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// What's New: which rows have notes, and that nothing is fetched before a click. The network is a fake.

private final class NotesFetcher: HTTPFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    private let answer: Result<String, FetchError>
    init(_ answer: Result<String, FetchError>) { self.answer = answer }
    var requests: [String] { lock.withLock { seen } }
    func fetch(_ url: URL, maxBytes: Int) async throws -> Data {
        lock.withLock { seen.append(url.absoluteString) }
        return Data(try answer.get().utf8)
    }
}

private func offer(notes: ReleaseNotes?) -> UpdateOffer {
    UpdateOffer(displayVersion: "2.0", buildVersion: "2.0", downloadURL: URL(string: "https://example.com/2.0.zip")!, format: .zip,
                source: .sparkle(feed: URL(string: "https://example.com/feed.xml")!), minimumAutoupdateVersion: "0", releaseNotes: notes)
}

@MainActor func registerReleaseNotesChecks() {
    let page = URL(string: "https://example.com/notes.html")!
    check("notes: a linked page is fetched on the click, never by a check, and stays on a skipped row") {
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer(notes: ReleaseNotes(content: .page(page), page: page)))),
                                                   outcome(app("Bravo"), .updateAvailable(offer(notes: nil))), outcome(app("Charlie"), .upToDate)])
        let fetcher = NotesFetcher(.success("<h1>Better</h1>"))
        controller.releaseNotes.fetcher = fetcher
        controller.skippedVersions = SkippedVersions(store: MemorySkippedVersionStore(), managed: ManagedPreferences(reader: NoManagedPreferences()))
        await runCheck(controller)
        try expect(controller.rows.filter { $0.releaseNotes != nil }.map(\.name) == ["Alpha"], "rows with notes")
        try expect(fetcher.requests.isEmpty, "the check fetched notes")
        controller.skipVersion(id: "/Fake/Alpha.app")
        let row = controller.rows.first { $0.name == "Alpha" }!
        try expect(row.isSkipped && row.releaseNotes != nil, "skipped row lost its notes")
        controller.releaseNotes.show(row)
        try expect(controller.releaseNotes.shown?.phase == .loading && controller.releaseNotes.shown?.version == "2.0", "not loading")
        await controller.releaseNotes.settle()
        try expect(controller.releaseNotes.shown?.phase == .ready(ReleaseNotesDocument(blocks: [.init(kind: .heading, text: "Better")])),
                   "phase: \(String(describing: controller.releaseNotes.shown?.phase))")
        try expect(fetcher.requests == [page.absoluteString], "requests: \(fetcher.requests)")
        controller.releaseNotes.close()
        try expect(controller.releaseNotes.shown == nil, "still shown")
    }
    check("notes: a failure or an empty page says so, and notes closed early stay closed") {
        let controller = makeController(outcomes: [outcome(app("Alpha"), .updateAvailable(offer(notes: ReleaseNotes(content: .page(page), page: page))))])
        await runCheck(controller)
        let notes = controller.releaseNotes
        for answer in [Result<String, FetchError>.failure(.offline("gone")), .failure(.http(404)), .failure(.tooLarge), .success("<p></p>")] {
            notes.fetcher = NotesFetcher(answer)
            notes.show(controller.rows[0]); await notes.settle()
            guard case .unavailable(let text)? = notes.shown?.phase, !text.isEmpty else { throw CheckFailure(description: "phase: \(String(describing: notes.shown))") }
            try expect(notes.shown?.page == page, "the browser link went")
        }
        notes.fetcher = NotesFetcher(.success("<p>Late</p>"))
        notes.show(controller.rows[0]); notes.close(); await notes.settle()
        try expect(notes.shown == nil, "reopened by itself")
    }
}
