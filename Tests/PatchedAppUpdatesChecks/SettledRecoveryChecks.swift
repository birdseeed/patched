import Foundation
import UpdateSources
import UpdateInstaller
@_spi(Testing) import PatchedClient

// An update left unfinished whose new version a later check finds installed: the banner and the history follow.

private func failedRun(_ start: Date, bundleID: String, detail: String) -> HistoryRun {
    HistoryRun(startedAt: start, finishedAt: start, trigger: .singleApp, appsChecked: 1, updatesFound: 1, items: [
        HistoryItem(name: "Alpha", bundleID: bundleID, oldVersion: "1.0", newVersion: nil, result: .failed,
                    reason: "Patched couldn't finish updating Alpha and may have left it closed. Choose Recover to put things right.",
                    detail: detail)])
}

@MainActor func registerSettledRecoveryChecks() {
    check("settled: a check closes an update found installed, clears the banner and marks its history line resolved") {
        let installer = FakeInstaller()
        installer.unfinished = 1
        let controller = makeController(outcomes: [outcome(app("Alpha", version: "2.0"), .upToDate)], installer: installer)
        let store = MemoryHistoryStore(runs: [failedRun(Date(timeIntervalSince1970: 1_000), bundleID: "com.example.alpha", detail: "unresolved")])
        controller.history = store
        let resolvedAt = Date(timeIntervalSince1970: 5_000)
        controller.historyNow = { resolvedAt }
        await controller.refreshInstallerState()
        try expect(controller.unfinishedCount == 1, "setup: banner count \(controller.unfinishedCount)")
        installer.settled = AppRecoveryResult(entries: [.init(targetPath: "/Fake/Alpha.app", result: .success(.completed),
                                                               bundleID: "com.example.alpha")])
        await runCheck(controller)
        try expect(controller.unfinishedCount == 0, "banner still up: \(controller.unfinishedCount)")
        try expect(controller.recoveryMessage?.contains("Alpha: the earlier update had finished") == true,
                   "message: \(String(describing: controller.recoveryMessage))")
        let run = store.runs()[0]
        try expect(run.items[0].resolvedAt == resolvedAt && !run.hasFailures && run.failuresAllResolved,
                   "history not resolved: \(run.items)")
        try expect(run.items[0].resultText == "Finished later" && run.summary.contains("1 finished later") && !run.summary.contains("failed"),
                   "wording: \(run.items[0].resultText) / \(run.summary)")
        try expect(controller.lastRun?.items.first?.resolvedAt == resolvedAt, "menu's last run not reloaded")
        // Nothing settled on the next check: the history is not touched again.
        await runCheck(controller)
        try expect(store.runs()[0].items[0].resolvedAt == resolvedAt, "history changed by a check that closed nothing")
    }

    check("settled: Recover that completes an update marks its history line resolved; one that reverts does not") {
        for (outcome, resolves) in [(RecoveryOutcome.completed, true), (.reverted, false)] {
            let installer = FakeInstaller()
            installer.unfinished = 1
            installer.recovery = AppRecoveryResult(entries: [.init(targetPath: "/Fake/Alpha.app", result: .success(outcome),
                                                                   bundleID: "com.example.alpha")])
            let controller = makeController(outcomes: [], installer: installer)
            let store = MemoryHistoryStore(runs: [failedRun(Date(timeIntervalSince1970: 1_000), bundleID: "com.example.alpha", detail: "recovery_ambiguous")])
            controller.history = store
            await runOperation(controller) { controller.recover() }
            try expect((store.runs()[0].items[0].resolvedAt != nil) == resolves, "\(outcome): \(store.runs()[0].items)")
        }
    }

    check("settled: only the newest Recover failure of that app is resolved; other failures and apps are left alone") {
        let id = "com.example.alpha"
        let older = failedRun(Date(timeIntervalSince1970: 1_000), bundleID: id, detail: "unresolved")
        let newer = failedRun(Date(timeIntervalSince1970: 2_000), bundleID: id, detail: "unresolved")
        let otherReason = failedRun(Date(timeIntervalSince1970: 3_000), bundleID: id, detail: "signature_invalid")
        let otherApp = failedRun(Date(timeIntervalSince1970: 4_000), bundleID: "com.example.bravo", detail: "unresolved")
        let store = MemoryHistoryStore(runs: [older, newer, otherReason, otherApp])
        store.markUnfinishedUpdateResolved(bundleID: id, at: Date(timeIntervalSince1970: 9_000))
        let byID = Dictionary(store.runs().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        try expect(byID[newer.id]?.items[0].resolvedAt != nil, "newest not resolved")
        for run in [older, otherReason, otherApp] {
            try expect(byID[run.id]?.items[0].resolvedAt == nil, "resolved the wrong line: \(run.items[0])")
            try expect(byID[run.id] == run, "changed an unrelated run")
        }
        try expect(byID[newer.id]?.outcome == .failed && byID[newer.id]?.startedAt == newer.startedAt, "run rewritten")
    }

    check("settled: the file store keeps resolvedAt, and a file without it still reads") {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("patched-settled-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let folder = FileSafety.realPath(base) ?? base
        let store = FileHistoryStore(folder: { folder })
        let run = failedRun(Date(timeIntervalSince1970: 1_000), bundleID: "com.example.alpha", detail: "unresolved")
        store.record(run)
        let raw = try String(contentsOfFile: folder + "/history.json", encoding: .utf8)
        try expect(!raw.contains("resolvedAt"), "nil resolvedAt was written: \(raw)")
        store.markUnfinishedUpdateResolved(bundleID: "com.example.alpha", at: Date(timeIntervalSince1970: 7_000))
        let reread = FileHistoryStore(folder: { folder }).runs()
        try expect(reread.first?.items.first?.resolvedAt == Date(timeIntervalSince1970: 7_000), "not kept: \(reread)")
        try expect(reread.first?.id == run.id && reread.count == 1, "run duplicated or replaced")
    }
}
