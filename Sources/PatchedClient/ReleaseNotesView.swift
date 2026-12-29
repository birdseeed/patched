import Foundation
import SwiftUI
import PatchedShell
import UpdateSources

// What's New beside an update: the developer's release notes, read before updating. They come from outside, so they
// are shown as plain text only (see `ReleaseNotesDocument`). Notes kept on a page of their own are fetched when
// someone presses What's New, never by a check, and the page itself opens in the browser only on a second click.

extension AppUpdateRow {
    /// The notes for the version on offer, when its source has any.
    public var releaseNotes: ReleaseNotes? {
        guard hasUpdateToShow || isSkipped, case .updateAvailable(let offer)? = outcome?.result else { return nil }
        return offer.releaseNotes
    }
}

/// Holds the notes on screen.
@MainActor public final class ReleaseNotesPresenter: ObservableObject {
    public enum Phase: Equatable { case loading, ready(ReleaseNotesDocument), unavailable(String) }
    public struct Shown: Identifiable, Equatable {
        public let id = UUID()
        public let name: String
        public let version: String
        public let page: URL?
        public var phase: Phase
    }
    @Published public private(set) var shown: Shown?
    /// nil fetches nothing: fixtures, and any run under the real-state tripwire.
    @_spi(Testing) public var fetcher: (any HTTPFetching)? = RealStateTripwire.isActive ? nil : URLSessionFetcher()
    private var loading: Task<Void, Never>?

    public init() {}

    /// A click on What's New.
    public func show(_ row: AppUpdateRow) {
        guard let notes = row.releaseNotes else { return }
        loading?.cancel()
        let next = Shown(name: row.name, version: row.latestVersion ?? "", page: notes.page, phase: .loading)
        shown = next
        let fetcher = fetcher ?? NoFetching()
        loading = Task { [weak self] in
            // Reading a long page takes a moment, so it happens off the main thread.
            let result = await Task.detached(priority: .userInitiated) { await ReleaseNotesLoader.load(notes, fetcher: fetcher) }.value
            // Closed, or another app's notes were asked for, while these were on their way.
            guard let self, !Task.isCancelled, self.shown?.id == next.id else { return }
            self.shown?.phase = Self.phase(result)
        }
    }
    public func close() { loading?.cancel(); loading = nil; shown = nil }
    /// For checks: returns once the notes asked for have arrived or failed.
    @_spi(Testing) public func settle() async { await loading?.value }

    static func phase(_ result: Result<ReleaseNotesDocument, RefusalReason>) -> Phase {
        switch result {
        case .success(let document) where !document.blocks.isEmpty: return .ready(document)
        case .success: return .unavailable(String(localized: "Patched couldn't find any text to show for this version."))
        case .failure(.offline): return .unavailable(String(localized: "Couldn't get the release notes. Check your internet connection and try again."))
        case .failure(.rateLimited): return .unavailable(String(localized: "GitHub isn't answering more requests from this network for now. Try again later."))
        case .failure(.tooLarge): return .unavailable(String(localized: "These release notes are too long to show here."))
        case .failure: return .unavailable(String(localized: "Couldn't get the release notes."))
        }
    }

    private struct NoFetching: HTTPFetching {
        func fetch(_ url: URL, maxBytes: Int) async throws -> Data { throw FetchError.transport("no network") }
    }
}

/// The sheet behind What's New. `openPage` opens the developer's page in the browser.
struct ReleaseNotesPresentation: ViewModifier {
    @ObservedObject var presenter: ReleaseNotesPresenter
    let openPage: (URL) -> Void

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { presenter.shown != nil }, set: { if !$0 { presenter.close() } })) {
            if let shown = presenter.shown {
                ReleaseNotesSheet(shown: shown, openPage: openPage) { presenter.close() }
            }
        }
    }
}

@_spi(Testing) public struct ReleaseNotesSheet: View {
    let shown: ReleaseNotesPresenter.Shown
    let openPage: (URL) -> Void
    let done: () -> Void
    @_spi(Testing) public init(shown: ReleaseNotesPresenter.Shown, openPage: @escaping (URL) -> Void, done: @escaping () -> Void) {
        self.shown = shown; self.openPage = openPage; self.done = done
    }

    @_spi(Testing) public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("What's new in \(shown.name) \(shown.version)").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Written by the app's developer. Patched shows it as plain text.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                if let page = shown.page {
                    Button("Open in Browser") { openPage(page) }.help(Text(verbatim: page.host ?? ""))
                }
                Spacer()
                Button(action: done) { Text("Done") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540, height: 460)
        .onExitCommand(perform: done)
    }

    @ViewBuilder private var content: some View {
        switch shown.phase {
        case .loading:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Getting the release notes…") }.font(.callout)
        case .unavailable(let reason):
            Text(verbatim: reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .ready(let document):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(document.blocks.enumerated()), id: \.offset) { _, block in ReleaseNotesBlockView(block: block) }
                    if document.shortened {
                        Text("These notes are longer than Patched shows.").font(.footnote).foregroundStyle(.secondary).padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 12)
                .textSelection(.enabled)
            }
        }
    }
}

/// `Text(verbatim:)` throughout: a plain `Text` reads Markdown, links included.
private struct ReleaseNotesBlockView: View {
    let block: ReleaseNotesDocument.Block

    var body: some View {
        switch block.kind {
        case .heading:
            text.font(.headline).padding(.top, 6).accessibilityAddTraits(.isHeader)
        case .paragraph:
            text
        case .bullet(let level):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // Its centre sits 4 pt above the first line's baseline, about half the height of a small letter.
                Circle().frame(width: 4, height: 4)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    .accessibilityHidden(true)
                text
            }
            .padding(.leading, CGFloat(level) * 16)
        case .code:
            text.font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
        }
    }
    private var text: some View { Text(verbatim: block.text).fixedSize(horizontal: false, vertical: true) }
}
