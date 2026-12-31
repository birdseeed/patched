import Foundation
import AppKit
import SwiftUI
@_spi(Testing) import UpdateSources
@_spi(Testing) import PatchedClient

// What people read about a copy that follows a long-term or test version: on Updates, on Applications and in the question
// asked before an upgrade. The rules themselves are checked in UpdateSourcesChecks/ReleaseTrackChecks.swift.

@MainActor func registerReleaseTrackWordingChecks() {
    check("release tracks: long-term, test and unidentified copies are explained in full on Updates, Applications and in the question; written to PATCHED_TRACK_PNGS") {
        func leaving(_ kind: ReleaseTrack.Kind, _ version: String) -> UpdateOffer {
            var marked = offer(version)
            marked.markForTesting(kind)
            return marked
        }
        let blender = app("Blender", version: "5.2.6"), password = app("1Password", version: "8.12.50-23.BETA")
        let controller = makeController(outcomes: [
            outcome(blender, .updateAvailable(leaving(.longTerm, "5.3.1"))),
            outcome(password, .updateAvailable(leaving(.test, "8.12.52"))),
            outcome(app("Firefox", version: "153.8.0"), .updateAvailable(offer("153.9.0"))),
            AppCheckOutcome(app: app("Thunderbird"), teamID: nil, source: nil, lowConfidence: false, installable: false,
                            result: .noSource, noSourceReason: .unknownTrack)])
        await runCheck(controller)
        let output = ProcessInfo.processInfo.environment["PATCHED_TRACK_PNGS"]
        func save(_ png: Data, _ name: String) throws {
            if let output { try png.write(to: URL(fileURLWithPath: "\(output)/\(name).png")) }
        }
        func contains(_ text: String, _ words: [String], _ place: String) throws {
            for word in words { try expect(text.contains(word), "\(place) does not show \"\(word)\": \(text)") }
        }
        for width in [NativeClientRootView.minimumWidth - 281, 808] {
            let updates = AppUpdatesView(controller: controller), list = AppsListView(controller: controller, showUpdate: { _ in })
            for dark in [false, true] {
                let suffix = "-\(Int(width))" + (dark ? "-dark" : "")
                try save(try paintView(updates, width: width, height: 440, dark: dark), "updates" + suffix)
                try save(try paintView(list, width: width, height: 440, dark: dark), "applications" + suffix)
            }
            try contains(try paintedText(updates.frame(width: width, height: 440)), ["long-term", "test version", "Upgrade"], "Updates at \(Int(width))")
            // The end of the reason, which one line had no room for.
            try contains(try paintedText(list.frame(width: width, height: 440)), ["ESR version"], "Applications at \(Int(width))")
        }
        for (name, from, to, words) in [("Blender", "5.2.6", "5.3.1", "a long-term version"), ("1Password", "8.12.50-23.BETA", "8.12.52", "a test version")] {
            let row = try controller.rows.first { $0.name == name }.unwrap()
            controller.update(id: row.id)
            let question = try controller.pendingUpgrade.unwrap()
            try expect(question.title == "Upgrade \(name) to \(to)?", question.title)
            try contains(question.message, [words, "(\(from))", "(\(to))", "Update All"], "The question")
            let alert = NSAlert()
            alert.messageText = question.title; alert.informativeText = question.message
            alert.addButton(withTitle: "Upgrade"); alert.addButton(withTitle: "Cancel")
            alert.layout()
            if let view = alert.window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try save(try bitmap.representation(using: .png, properties: [:]).unwrap(), "question-\(name)")
            }
            controller.cancelUpgrade()
            try expect(controller.pendingUpgrade == nil, "the question stayed")
        }
    }
}
