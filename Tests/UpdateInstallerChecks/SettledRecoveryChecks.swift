import Foundation
import UpdateSources
import UpdateInstaller

// A check closes an unfinished update on its own only when the new version is already installed and verified.
func registerSettledRecoveryChecks() {
    check("settled: pkg left unfinished while Installer ran, then installed: a check completes it and keeps the backup") {
        let w = try packageWorld()
        let running = Flag(true)
        let waiter = VersionPollingWaiter(timeout: 0.3, interval: 0.02, stableReads: 2)
        try await expectRefusal("unresolved") {
            _ = try await adminInstaller(w.box, admin: adminPath(waiter: waiter), downloader: w.downloader, installerRunning: { running.value })
                .update(appAt: w.target, offer: offer(v2pkg, format: .pkg), installable: true, admin: AdminInteraction())
        }
        try expectEqual(unfinished(w.box).count, 1, "setup: no unfinished journal")
        // Installer finishes after Patched stopped waiting, but is still open: nothing is judged yet.
        try installByInstaller(w.target)
        try expectEqual(await adminInstaller(w.box, admin: nil, installerRunning: { running.value }).resolveSettledJournals().count, 0)
        try expectEqual(unfinished(w.box).count, 1, "closed while Installer runs")
        running.value = false
        let reports = await adminInstaller(w.box, admin: nil, installerRunning: { running.value }).resolveSettledJournals()
        try expectEqual(reports.map { try? $0.result.get() }, [.completed])
        try expectEqual(reports.map(\.bundleID), [bundleID])
        try expect(unfinished(w.box).isEmpty, "journal left unfinished")
        try expectEqual(try version(w.target), "2.0")
        try expectEqual(try version(w.box.locations.backups + backupBundle), "1.0", "backup of the previous version lost")
        // A second check finds nothing to do.
        try expectEqual(await adminInstaller(w.box, admin: nil).resolveSettledJournals().count, 0)
    }

    check("settled: pkg journal with the old app still in place, or a wrong version or Team ID, is left for Recover") {
        for change in ["none", "version", "team"] {
            let w = try packageWorld()
            let waiter = VersionPollingWaiter(timeout: 0.3, interval: 0.02, stableReads: 2)
            try await expectRefusal("unresolved") {
                _ = try await adminInstaller(w.box, admin: adminPath(waiter: waiter), downloader: w.downloader, installerRunning: { true })
                    .update(appAt: w.target, offer: offer(v2pkg, format: .pkg), installable: true, admin: AdminInteraction())
            }
            switch change {
            case "version": try installByInstaller(w.target, short: "1.5", build: "150")
            case "team": try installByInstaller(w.target, team: "BBBBBBBBBB")
            default: break
            }
            let before = try version(w.target)
            try expectEqual(await adminInstaller(w.box, admin: nil).resolveSettledJournals().count, 0, change)
            try expectEqual(unfinished(w.box).count, 1, "\(change): journal closed")
            try expectEqual(try version(w.target), before, "\(change): target changed")
        }
    }

    check("settled: a crash after the swap with the new app verified is completed by a check; before the swap it is not") {
        let url = "https://example.test/v2.zip"
        let w = try world()
        do {
            _ = try await installer(w.box, downloader: w.downloader, crashAt: .prepared).update(appAt: w.target, offer: offer(url))
            throw CheckFailure(description: "no crash")
        } catch is SimulatedCrash {}
        try expectEqual(await installer(w.box).resolveSettledJournals().count, 0, "a never-swapped update was closed")
        try expectEqual(unfinished(w.box).count, 1)
        try expectEqual(try version(w.target), "1.0")
        _ = await installer(w.box).recover()

        let s = try world()
        do {
            _ = try await installer(s.box, downloader: s.downloader, crashAt: .swapped).update(appAt: s.target, offer: offer(url))
            throw CheckFailure(description: "no crash")
        } catch is SimulatedCrash {}
        // An app still running from the old bundle in staging is left for Recover to ask about.
        guard let journal = unfinished(s.box).first else { throw CheckFailure(description: "setup: no journal") }
        let running = FakeRunningApps(); running.set(running: journal.stagedBundlePath, willQuit: true)
        try expectEqual(await installer(s.box, running: running).resolveSettledJournals().count, 0, "closed with the old app running")
        let reports = await installer(s.box).resolveSettledJournals()
        try expectEqual(reports.map { try? $0.result.get() }, [.completed])
        try expectConsistent(s, new: true)
    }

    check("settled: a crash after the swap whose new app fails verification is left for Recover, untouched") {
        let w = try world()
        do {
            _ = try await installer(w.box, downloader: w.downloader, crashAt: .swapped)
                .update(appAt: w.target, offer: offer("https://example.test/v2.zip"))
            throw CheckFailure(description: "no crash")
        } catch is SimulatedCrash {}
        let failing = FakeVerifier(failSignatureAt: [w.target], onlyVersion: "2.0")
        try expectEqual(await installer(w.box, verifier: failing).resolveSettledJournals().count, 0)
        try expectEqual(unfinished(w.box).map(\.phase), [.swapped], "journal moved on")
        try expectEqual(try version(w.target), "2.0", "a check swapped the old app back")
    }
}
