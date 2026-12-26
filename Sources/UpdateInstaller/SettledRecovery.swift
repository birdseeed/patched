import Foundation

// Recovery that a check may run on its own. An update can stop short of its last journal write and still end with the
// new version installed: Apple's Installer finished after Patched stopped waiting for it, or Patched quit after the
// swap. The journal then keeps the "earlier update did not finish" banner up although nothing is left to put right.
// A check closes such a journal, but only when the app at the target already verifies as the update in every way the
// uninterrupted run would have required. Everything else still waits for Recover.

extension SwapEngine {
    /// True when recovering this journal would only confirm an update that is already installed and verified, so it
    /// cannot put an older version back, swap the target, or need the app to quit. Read-only.
    func isSettledByInstalledUpdate(_ journal: TransactionJournal) -> Bool {
        guard journal.kind == .update, !journal.isTerminal, (try? validate(journal)) != nil else { return false }
        if journal.isPrivileged {
            guard [.prepared, .swapped, .swapBack].contains(journal.phase) else { return false }
            if journal.viaInstaller == true {
                // Recover accepts a fully verified install even with Installer still open; a check, which nobody
                // asked for, waits until Installer has quit so it never closes a journal while a package may still
                // be writing (its scripts can change files outside the signed bundle).
                guard !installerRunning() else { return false }
                if case .installed = judgePackage(journal) { return true }
                return false
            }
            // The same condition recoverPrivileged completes on.
            return (journal.fromAppStore == true || journal.newShortVersion != journal.oldShortVersion || journal.newBuild != journal.oldBuild)
                && (try? verifyInstalled(journal)) != nil
        }
        // Without admin rights: the swap happened and the new bundle is in place. Recovery then backs up the old
        // bundle (which is in staging or already in backups) and finishes; it never touches the target.
        guard journal.phase == .swapped || journal.phase == .backingUp || journal.phase == .backedUp,
              let new = journal.newIdentity, FileSafety.directoryIdentity(journal.targetPath) == new,
              (try? verifyInstalled(journal)) != nil else { return false }
        let staged = FileSafety.directoryIdentity(journal.stagedBundlePath)
        if staged == journal.oldIdentity { return true }
        return staged == nil && (journal.phase == .backingUp || journal.phase == .backedUp) && ((try? backupEvidence(journal)) ?? false)
    }
}

extension UpdateInstaller {
    /// Closes every unfinished journal whose update is already installed and verified (see
    /// `SwapEngine.isSettledByInstalledUpdate`), as Recover would. Journals that need a real decision, a running app to
    /// quit, or an app that is busy updating are left alone and not reported; only completed journals are. Safe to call after every check.
    public func resolveSettledJournals() async -> [RecoveryReport] {
        guard (try? locations.prepare()) != nil else { return [] }
        var reports: [RecoveryReport] = []
        for journal in store.all().journals where !journal.isTerminal && journal.kind == .update {
            // A run in progress holds this lock for the whole update, so its journal is never judged half-way.
            guard let lock = try? AppLock(directory: locations.transactions, bundleID: journal.bundleID) else { continue }
            defer { withExtendedLifetime(lock) {} }
            // Judged again under the lock: the journal may have moved on since it was listed.
            guard let current = store.all().journals.first(where: { $0.id == journal.id }),
                  engine.isSettledByInstalledUpdate(current) else { continue }
            // Recovery of a settled journal never swaps or deletes the target, but an app still running from the
            // staged copy (or the bundle about to be moved into backups) is left for Recover to ask about.
            guard engine.pathsAtRisk(current).allSatisfy({ $0 == current.targetPath
                    || runningApps.runningInstances(bundleID: current.bundleID, path: $0).isEmpty }) else { continue }
            // Anything short of a completed update (a refusal, or the app changing under us) stays for Recover.
            guard let recovered = try? engine.recover(current), recovered.outcome == .completed else { continue }
            reports.append(RecoveryReport(journalID: current.id, bundleID: current.bundleID, targetPath: current.targetPath,
                                          result: .success(.completed), leftovers: recovered.leftovers))
        }
        return reports
    }
}
