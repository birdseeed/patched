import Foundation
@_spi(Testing) import PatchedClient

// The once-per-version "You're running Patched X" line and the shared release-notes URL builder. Fake store
// and opener only: nothing real is read, written or opened.

@MainActor func registerWhatsNewChecks() {
    func notice(_ version: String?, stored: String? = nil, store: MemoryWhatsNewStore? = nil)
        -> (WhatsNewNotice, MemoryWhatsNewStore, RecordingOpener) {
        let store = store ?? MemoryWhatsNewStore(lastAcknowledgedVersion: stored)
        let opener = RecordingOpener()
        return (WhatsNewNotice(version: version, store: store, opener: opener), store, opener)
    }

    check("whats new: shows when nothing is stored, and when the stored version is older") {
        try expect(notice("0.6.0").0.isShowing, "not shown with nothing stored")
        try expect(notice("0.6.0", stored: "0.5.2").0.isShowing, "not shown for an older stored version")
    }

    check("whats new: hidden when the stored version is the running one") {
        try expect(!notice("0.6.0", stored: "0.6.0").0.isShowing, "shown again for the same version")
    }

    check("whats new: dismiss stores the version, hides, and opens nothing") {
        let (n, store, opener) = notice("0.6.0")
        n.dismiss()
        try expect(!n.isShowing, "still showing after dismiss")
        try expect(store.lastAcknowledgedVersion == "0.6.0", "stored: \(store.lastAcknowledgedVersion ?? "nil")")
        try expect(opener.nothingOpened, "dismiss opened something")
        try expect(!notice("0.6.0", store: store).0.isShowing, "a second notice on the same store is showing")
    }

    check("whats new: What's new opens this version's notes and hides") {
        let (n, store, opener) = notice("0.6.0")
        n.openNotes()
        try expect(opener.urls.map(\.absoluteString) == ["https://patched.im/releases#v0-6-0"], "opened \(opener.urls)")
        try expect(!n.isShowing, "still showing after opening")
        try expect(store.lastAcknowledgedVersion == "0.6.0", "stored: \(store.lastAcknowledgedVersion ?? "nil")")
    }

    check("whats new: a dev or missing version is never shown and has no link") {
        for version in ["0.6.0-dev", nil] as [String?] {
            let (n, store, opener) = notice(version)
            try expect(!n.isShowing && n.notesURL == nil, "shown for \(version ?? "nil")")
            n.openNotes()
            try expect(opener.nothingOpened && store.lastAcknowledgedVersion == nil, "acted for \(version ?? "nil")")
        }
    }

    check("release notes URL: dotted digits only, dots become dashes") {
        try expect(PatchedReleaseNotes.url(for: "0.6.0")?.absoluteString == "https://patched.im/releases#v0-6-0", "0.6.0")
        try expect(PatchedReleaseNotes.url(for: "12")?.absoluteString == "https://patched.im/releases#v12", "12")
        for bad in ["", "0.6.", ".6", "0.6.0-dev", "v0.6.0", "0.6.0\n", "0..6"] {
            try expect(PatchedReleaseNotes.url(for: bad) == nil, "built a URL for \(bad.debugDescription)")
        }
        try expect(PatchedReleaseNotes.indexURL.absoluteString == "https://patched.im/releases", "index")
        try expect(SelfUpdate(version: "0.6.0", url: PatchedReleaseNotes.indexURL).releaseNotesURL == PatchedReleaseNotes.url(for: "0.6.0"), "self-update link differs")
    }
}
